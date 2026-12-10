--[[
    room.lua
    坦克大战(20001)房间服务（骨架版）

    职责：
      1. 继承 BaseRoom，复用房间基础能力
      2. 接收帧网关（udpGate / wsFrameGate）转发的 HELLO / INPUT / 超时事件
      3. 以 30Hz 推进逻辑帧，并把帧广播回所有在线的帧网关

    说明：
      - 当前只做“输入 -> 帧广播”的链路验证，不实现具体玩法
      - 控制类消息（进房、准备、结算）仍走现有 wss
]]

local skynet = require "skynet"
local log = require "log"
local BaseRoom = require "games.baseRoom"
local config = require "games.20001.config"
local Logic = require "games.20001.logic"
local proto = require "games.20001.proto"
local Map = require "games.20001.map"

-- 帧同步网关列表：微信走 UDP，浏览器走 WebSocket，房间帧需要同时广播到两侧
local FRAME_GATES = { ".udpGate", ".wsFrameGate" }

local Room = {}
setmetatable(Room, { __index = BaseRoom })
Room.__index = Room

local roomInstance = nil

-- 构造函数
function Room:new()
    local obj = BaseRoom:new()
    setmetatable(obj, self)
    obj.config = config
    return obj
end

-- 初始化房间
function Room:init(data)
    BaseRoom.init(self, data)

    self.roomInfo.playerNum = #self.roomInfo.playerids
    self.roomInfo.nowPlayerNum = #self.roomInfo.playerids
    self.roomInfo.roomStatus = config.ROOM_STATUS.START
    self.roomInfo.gameStartTime = os.time()
    self.roomInfo.roomGameTime = config.ROOM_GAME_TIME

    -- UDP 端点信息由 games/server 从节点配置透传，供后续下发给客户端
    self.roomInfo.udpHost = data.udpHost
    self.roomInfo.udpPort = data.udpPort
    self.roomInfo.udpPublicHost = data.udpPublicHost
    self.roomInfo.udpPublicPort = data.udpPublicPort
    -- 浏览器端帧同步使用 WebSocket 端点（与 UDP 同一套协议）
    self.roomInfo.frameWsPublicUrl = data.frameWsPublicUrl

    -- 初始化匹配房玩家：BaseRoom.init 只记 playerids，players 表要在这里建
    self:_initMatchRoomPlayers(data)

    self.frame = 0
    self.inputs = {}       -- frame -> { [seat] = { buttons, aim, flags } }
    self.lastInputs = {}   -- seat -> 最近一次输入
    self.running = false

    -- 地图：当前用硬编码测试图验证绘制链路，之后替换为关卡表 / Map.generate(seed)
    self.mapData = Map.createTest()
    self.mapPacket = proto.packMap(self.mapData)

    -- 出生点：每个座位一个格子，随机但由服务端统一下发，保证各端一致
    self.spawns = Map.pickSpawns(self.roomInfo.playerNum, config.MAP_COLS, config.MAP_ROWS, data.mapSeed)
    self.spawnPacket = proto.packSpawn(self.spawns)

    -- 队伍标记：每个座位一个 team（0~15）；匹配层没给时默认每座位独立成队
    local teamFlags = {}
    for seat = 1, self.roomInfo.playerNum do
        local team = data.teamFlags and tonumber(data.teamFlags[seat])
        if team == nil then
            team = seat - 1
        end
        team = math.max(0, math.min(config.MAX_TEAMS - 1, math.floor(team)))
        teamFlags[seat] = team
    end
    self.roomInfo.teamFlags = teamFlags

    -- 基础玩法参数：速度、子弹、血量、队伍等统一由服务端下发
    self.configPacket = proto.packGameConfig(config.GAME_PARAMS, teamFlags)

    -- 服务端权威战斗世界
    self.logic = Logic.new({
        roomid = data.roomid,
        map = self.mapData,
        spawns = self.spawns,
        params = config.GAME_PARAMS,
        teamFlags = teamFlags,
        maxHp = config.GAME_PARAMS.TANK_HP or 1,
        friendlyFire = config.GAME_PARAMS.FRIENDLY_FIRE ~= false,
    })
    self.latestSnapshotPacket = proto.packSnapshot(self.logic:snapshot())

    log.info("%s Room20001:init players=%d udp=%s:%s",
        self:getRoomLogTag(), self.roomInfo.nowPlayerNum,
        tostring(self.roomInfo.udpPublicHost), tostring(self.roomInfo.udpPublicPort))
end

--[[
    启动 30Hz 帧循环
    说明：skynet.timeout 的参数单位是 1/100 秒，3 约等于 30Hz。
]]
function Room:startLoop()
    if self.running then
        return
    end
    self.running = true
    skynet.timeout(3, function()
        self:onTick()
    end)
end

--[[
    单帧推进：收集本帧输入，推进逻辑，广播帧
]]
function Room:onTick()
    if not self.running then
        return
    end

    local ok, err = pcall(function()
        self.frame = self.frame + 1
        local frameInputs = self.inputs[self.frame] or {}
        local entries = {}

        for seat = 1, self.roomInfo.playerNum do
            local inp = frameInputs[seat] or self.lastInputs[seat]
            if inp then
                entries[#entries + 1] = {
                    seat = seat,
                    buttons = inp.buttons,
                    aim = inp.aim,
                }
                if frameInputs[seat] then
                    self.lastInputs[seat] = frameInputs[seat]
                end
            end
        end

        local snapshot = self.logic:step(entries)

        -- 同一帧广播给所有在线的帧网关（UDP / WebSocket 各一份）
        local packet = proto.packFrame(self.frame, entries)
        for _, gateName in ipairs(FRAME_GATES) do
            local gate = skynet.localname(gateName)
            if gate then
                skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, packet)
            end
        end

        -- 权威快照 10Hz；状态哈希 2 秒一次
        if self.frame % 3 == 0 then
            local snapPacket, snapBody = proto.packSnapshot(snapshot)
            self.latestSnapshotPacket = snapPacket
            for _, gateName in ipairs(FRAME_GATES) do
                local gate = skynet.localname(gateName)
                if gate then
                    skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, snapPacket)
                end
            end
            if self.frame % 60 == 0 then
                local hash = self.logic:hash()
                log.info("%s STATE_HASH frame=%d hash=%d text=%s",
                    self:getRoomLogTag(), self.frame, hash, self.logic:hashText())
                local hashPacket = proto.packStateHash(self.frame, hash)
                for _, gateName in ipairs(FRAME_GATES) do
                    local gate = skynet.localname(gateName)
                    if gate then
                        skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, hashPacket)
                    end
                end
            end
        end

        self.inputs[self.frame] = nil

        -- 只保留最近 90 帧输入，避免长时间运行内存增长
        if self.frame % 30 == 0 then
            local minFrame = self.frame - 90
            for f in pairs(self.inputs) do
                if f < minFrame then
                    self.inputs[f] = nil
                end
            end
        end
    end)

    if not ok then
        log.error("%s Room20001 tick error: %s", self:getRoomLogTag(), tostring(err))
    end

    if not self.running then
        return
    end

    -- 房间级超时：每 30 帧（约 1 秒）检查一次，超过 roomGameTime（默认 600 秒）结束本局
    if self.frame % 30 == 0 then
        self:checkRoomTimeout()
        if not self.running then
            return
        end
    end

    skynet.timeout(3, function()
        self:onTick()
    end)
end

--[[
    初始化匹配房玩家
    @param data table 房间数据（含 gameData.rate / gameData.robots）
    说明：BaseRoom.connectGame 依赖 self.players[userid]，不建表会导致 wss 握手直接失败
]]
function Room:_initMatchRoomPlayers(data)
    local gameData = data.gameData or {}
    local robotCnt = 0

    local function isRobot(userid)
        if gameData.robots and #gameData.robots > 0 and userid and userid > 0 then
            for _, id in pairs(gameData.robots) do
                if id == userid then
                    return true
                end
            end
        end
        return false
    end

    for seat, userid in pairs(self.roomInfo.playerids) do
        local bRobot = isRobot(userid)
        local status = config.PLAYER_STATUS.LOADING
        if bRobot then
            status = config.PLAYER_STATUS.READY
            robotCnt = robotCnt + 1
        else
            self:setUserStatus(userid, self.gConfig.USER_STATUS.GAMEING, self.roomInfo.gameid,
                self.roomInfo.roomid, self.roomInfo.addr, self.roomInfo.shortRoomid, self.roomInfo.gatewayUrl)
        end
        local cp = gameData.rate and gameData.rate[seat] or 0
        self:checkUserInfo(userid, seat, status, bRobot, cp)
    end

    self.roomInfo.robotCnt = robotCnt
    log.info("%s Room20001 players init=%d robots=%d", self:getRoomLogTag(), #self.roomInfo.playerids, robotCnt)
end

--[[
    UDP HELLO：确认玩家在本房间，返回座位
    @param userid number 玩家 ID
    @param token string 一次性 token（骨架阶段暂时忽略）
    @return boolean, number
]]
function Room:udpHello(userid, token)
    for _, id in pairs(self.roomInfo.playerids) do
        if id == userid then
            -- TODO: 校验 udpToken（短时效 HMAC，绑定 userid + roomid）
            local player = self.players[userid]
            if player then
                player.status = config.PLAYER_STATUS.PLAYING
            end
            return true, self:getPlayerSeat(userid), self.frame
        end
    end
    return false, 0, 0
end

--[[
    UDP 输入：按帧号缓存，等待帧循环消费
    @param sid string 会话 ID
    @param userid number 玩家 ID
    @param seat number 座位
    @param payload string INPUT 包体
]]
function Room:udpInput(sid, userid, seat, payload)
    local frame, buttons, aim, flags = proto.unpackInput(payload)
    if not frame then
        return
    end
    if not seat or seat < 1 or seat > self.roomInfo.playerNum then
        return
    end
    -- 只接受当前帧附近窗口内的输入，防止客户端用超大帧号撑爆内存
    if frame < self.frame - 30 or frame > self.frame + 120 then
        return
    end

    self.inputs[frame] = self.inputs[frame] or {}
    self.inputs[frame][seat] = {
        buttons = buttons,
        aim = aim,
        flags = flags,
    }
end

--[[
    UDP 会话超时：标记玩家离线，后续可接 AI 托管
]]
function Room:udpTimeout(sid, userid)
    local p = self.players[userid]
    if p then
        p.status = config.PLAYER_STATUS.OFFLINE
        local seat = self:getPlayerSeat(userid)
        if seat then
            -- 掉线期间按中立输入推进，避免幽灵车继续移动/开火
            self.lastInputs[seat] = { buttons = 0, aim = 0 }
        end
    end
    log.info("%s Room20001 udp timeout userid=%s sid=%s",
        self:getRoomLogTag(), tostring(userid), tostring(sid))
end

-- 兼容 wss 连接路径：连接成功后启动帧循环
function Room:connectGame(userid, client_fd)
    local ok = BaseRoom.connectGame(self, userid, client_fd)
    if ok then
        self:startLoop()
    end
    return ok
end

-- 房间结束
function Room:roomEnd(code)
    self.running = false
    for _, gateName in ipairs(FRAME_GATES) do
        local gate = skynet.localname(gateName)
        if gate then
            skynet.send(gate, "lua", "closeRoom", self.roomInfo.roomid)
        end
    end
    self:destroy()
end

-- 停止房间
function Room:stop()
    self.running = false
    self:destroy()
end

-- 命令接口
local CMD = {}

--[[
    初始化房间
    @param data table 房间数据
]]
function CMD.start(data)
    roomInstance = Room:new()
    roomInstance:init(data)
    roomInstance:startLoop()
end

-- 连接游戏（wss 兼容）
function CMD.connectGame(userid, client_fd)
    if roomInstance then
        return roomInstance:connectGame(userid, client_fd)
    end
    return false
end

-- 停止房间
function CMD.stop()
    if roomInstance then
        roomInstance:stop()
    end
end

-- 返回 UDP 端点，供后续房间信息下发
--[[
    给帧网关用：HELLO 完成、会话登记之后再取，网关直接单发给该客户端。
    避免“房间广播时该 sid 还没进会话表”的竞态，也不需要周期性重播。
]]
function CMD.getInitPackets()
    if not roomInstance then
        return {}
    end
    return { roomInstance.mapPacket, roomInstance.spawnPacket, roomInstance.configPacket, roomInstance.latestSnapshotPacket }
end

-- 兼容旧调用：只取第一个初始化包
function CMD.getInitPacket()
    local list = CMD.getInitPackets()
    return list[1]
end

function CMD.getLatestSnapshotPacket()
    if not roomInstance then
        return nil
    end
    return roomInstance.latestSnapshotPacket
end

function CMD.getUdpEndpoint()
    if not roomInstance then
        return nil
    end
    return {
        host = roomInstance.roomInfo.udpPublicHost,
        port = roomInstance.roomInfo.udpPublicPort,
    }
end

-- 返回浏览器端帧同步端点（WebSocket 地址），未配置时为 nil
function CMD.getFrameEndpoint()
    if not roomInstance then
        return nil
    end
    local url = roomInstance.roomInfo.frameWsPublicUrl
    if not url or url == "" then
        return nil
    end
    return { url = url }
end

-- 帧同步握手（UDP / WebSocket 共用）
function CMD.udpHello(userid, token)
    if roomInstance then
        return roomInstance:udpHello(userid, token)
    end
    return false, 0
end

-- UDP 输入
function CMD.udpInput(sid, userid, seat, payload)
    if roomInstance then
        roomInstance:udpInput(sid, userid, seat, payload)
    end
end

-- UDP 超时
function CMD.udpTimeout(sid, userid)
    if roomInstance then
        roomInstance:udpTimeout(sid, userid)
    end
end

skynet.start(function()
    skynet.dispatch("lua", function(session, source, cmd, ...)
        local f = CMD[cmd]
        if not f then
            return
        end
        -- 用 table 承接 pcall 的全部返回值，避免多返回值被截断（udpHello 要回 seat/frame）
        local results = { pcall(f, ...) }
        local ok = results[1]
        if not ok then
            log.error("Room20001 %s error: %s", tostring(cmd), tostring(results[2]))
        end
        if session ~= 0 then
            if ok then
                local unpack = table.unpack or unpack
                skynet.ret(skynet.pack(unpack(results, 2)))
            else
                skynet.ret(skynet.pack(nil))
            end
        end
    end)
end)
