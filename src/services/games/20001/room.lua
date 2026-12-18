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

-- 快照下发间隔（帧），由配置决定，便于按带宽整体降频
local SNAPSHOT_EVERY_FRAMES = math.max(1, math.floor(tonumber(config.SNAPSHOT_EVERY_FRAMES) or 3))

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

    -- 活跃座位：好友房可能出现空位（如 4 人房只坐 1、3 号位），不能按连续 1..N 处理
    self.seats = {}
    self.seatSet = {}
    for seat, userid in pairs(self.roomInfo.playerids or {}) do
        if userid and userid ~= 0 then
            local s = math.floor(tonumber(seat) or 0)
            if s > 0 and not self.seatSet[s] then
                self.seatSet[s] = true
                self.seats[#self.seats + 1] = s
            end
        end
    end
    table.sort(self.seats)
    self.roomInfo.playerNum = #self.seats
    self.roomInfo.nowPlayerNum = #self.seats
    -- 匹配成功后先进入等待阶段，等所有客户端 clientReady 再开始对局
    self.roomInfo.roomStatus = config.ROOM_STATUS.WAITTING_CONNECT
    self.roomInfo.gameStartTime = 0
    self.roomInfo.roomGameTime = config.ROOM_GAME_TIME
    self.roomInfo.waitReadyTime = math.max(1, math.floor(tonumber(data.waitReadyTime) or config.ROOM_WAIT_READY_TIME or 15))
    self.roomInfo.roomWaitingConnectTime = self.roomInfo.waitReadyTime

    -- 帧同步端点由 games/server 从 clusterConfig 透传，统一 URL 形式
    self.roomInfo.udpUrl = data.udpUrl
    self.roomInfo.frameWsUrl = data.frameWsUrl

    -- 初始化匹配房玩家：BaseRoom.init 只记 playerids，players 表要在这里建
    self:_initMatchRoomPlayers(data)

    -- 加载 sproto 协议：客户端进游戏区后要用 clientReady 取帧同步端点
    self:loadSproto()

    self.frame = 0
    self.inputs = {}       -- frame -> { [seat] = { buttons, aim, flags } }
    self.lastInputs = {}   -- seat -> 最近一次输入
    self.running = false
    self.gameStartPacket = nil

    -- 地图：当前用硬编码测试图验证绘制链路，之后替换为关卡表 / Map.generate(seed)
    self.mapData = Map.createTest()
    self.mapPacket = proto.packMap(self.mapData)

    -- 出生点：每个真实座位一个格子，随机但由服务端统一下发，保证各端一致
    local picked = Map.pickSpawns(#self.seats, config.MAP_COLS, config.MAP_ROWS, data.mapSeed)
    self.spawns = {}
    for i, seat in ipairs(self.seats) do
        local cell = picked[i]
        self.spawns[#self.spawns + 1] = { seat = seat, row = cell.row, col = cell.col }
    end
    self.spawnPacket = proto.packSpawn(self.spawns)

    -- 队伍标记：按真实座位号索引（0~15）；匹配层没给时默认每座位独立成队
    local teamFlags = {}
    for _, seat in ipairs(self.seats) do
        local team = data.teamFlags and tonumber(data.teamFlags[seat])
        if team == nil then
            team = seat - 1
        end
        team = math.max(0, math.min(config.MAX_TEAMS - 1, math.floor(team)))
        teamFlags[seat] = team
    end
    self.roomInfo.teamFlags = teamFlags

    -- 本局队伍总数（去重）：只剩一支队伍存活时结束本局
    self.teamCount = 0
    do
        local seen = {}
        for _, seat in ipairs(self.seats) do
            local team = teamFlags[seat]
            if not seen[team] then
                seen[team] = true
                self.teamCount = self.teamCount + 1
            end
        end
    end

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
    self.latestSnapshotPacket = proto.packSnapshot(self.logic:snapshot(), self.logic:hash())

    self:initWaitingState()
    self:startWaitReadyTimer()

    log.info("%s Room20001:init players=%d udp=%s ws=%s waitReady=%ss",
        self:getRoomLogTag(), self.roomInfo.nowPlayerNum,
        tostring(self.roomInfo.udpUrl), tostring(self.roomInfo.frameWsUrl), self.waitReadyTime)
end

--[[
    初始化等待阶段状态：记录已 clientReady 的座位；机器人自动视为 ready
]]
function Room:initWaitingState()
    self.readySeats = {}
    self.readyCount = 0
    self.waitReadyTime = self.roomInfo.waitReadyTime or 15
    self.waitEndTime = os.time() + self.waitReadyTime
    self.waitToken = (self.waitToken or 0) + 1
    for _, seat in ipairs(self.seats) do
        if self:isRobotBySeat(seat) then
            self.readySeats[seat] = true
            self.readyCount = self.readyCount + 1
        end
    end
end

--[[
    构造 readyStatus 推送内容（已就绪座位号升序 + 剩余等待秒数）
]]
function Room:getReadyStatusPayload()
    local readySeats = {}
    for _, seat in ipairs(self.seats) do
        if self.readySeats[seat] then
            readySeats[#readySeats + 1] = seat
        end
    end
    return {
        readyCount = #readySeats,
        totalCount = #self.seats,
        readySeats = readySeats,
        remainTime = math.max(0, (self.waitEndTime or os.time()) - os.time()),
    }
end

--[[
    向所有已连接客户端广播当前等待准备状态
]]
function Room:broadcastReadyStatus()
    if not self.send_request then
        return
    end
    local payload = self:getReadyStatusPayload()
    self:sendToAllClient("readyStatus", payload)
    log.info("%s readyStatus %d/%d seats=%s remain=%ds", self:getRoomLogTag(),
        payload.readyCount, payload.totalCount, UTILS.tableToString(payload.readySeats), payload.remainTime)
end

--[[
    等待所有客户端 clientReady；超时则带 READY_TIMEOUT 原因解散房间
]]
function Room:startWaitReadyTimer()
    if #self.seats == 0 then
        return
    end
    if self.readyCount >= #self.seats then
        self:startGame()
        return
    end
    local token = self.waitToken
    skynet.timeout(self.waitReadyTime * 100, function()
        if self.waitToken ~= token then
            return
        end
        if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT then
            return
        end
        if self.readyCount >= #self.seats then
            return
        end
        log.info("%s 等待客户端准备超时 ready=%d/%d，解散房间", self:getRoomLogTag(), self.readyCount, #self.seats)
        self:roomEnd(config.ROOM_END_FLAG.READY_TIMEOUT)
    end)
end

--[[
    开始对局：所有客户端就绪后调用，启动 30Hz 帧循环
]]
function Room:startGame()
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT then
        return
    end
    self.waitToken = (self.waitToken or 0) + 1
    self.roomInfo.roomStatus = config.ROOM_STATUS.START
    self.roomInfo.gameStartTime = os.time()
    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
        local player = userid and self.players[userid]
        if player then
            player.status = config.PLAYER_STATUS.PLAYING
        end
    end
    log.info("%s 所有客户端已 ready，开始对局", self:getRoomLogTag())
    -- 先广播开局通知，再启动帧循环，保证客户端收到 GAME_START 后出的第一帧就是第 1 帧
    self.gameStartPacket = proto.packGameStart(self.frame)
    for _, gateName in ipairs(FRAME_GATES) do
        local gate = skynet.localname(gateName)
        if gate then
            skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, self.gameStartPacket)
        end
    end
    self:startLoop()
end

--[[
    客户端 clientReady 处理：标记座位 ready、广播状态、全部就绪则开始
]]
function Room:onClientReady(userid)
    if self.roomInfo.roomStatus == config.ROOM_STATUS.WAITTING_CONNECT then
        local seat = self:getPlayerSeat(userid)
        if seat and self.seatSet[seat] and not self.readySeats[seat] then
            self.readySeats[seat] = true
            self.readyCount = self.readyCount + 1
            local player = self.players[userid]
            if player then
                player.status = config.PLAYER_STATUS.READY
            end
            self:broadcastReadyStatus()
            if self.readyCount >= #self.seats then
                self:startGame()
            end
        end
    end
    self:sendPlayerInfos(userid)
end

--[[
    获取本局对局统计（供结算使用）
    返回按座位索引：{ seat, userid, team, enemyKills, friendlyHits }
    enemyKills：击毁其他 team 坦克数量
    friendlyHits：误伤自己 team 坦克次数（包含自己）
]]
function Room:getBattleStats()
    local stats = self.logic and self.logic:getAllStats() or {}
    local result = {}
    for _, seat in ipairs(self.seats) do
        local s = stats[seat] or { enemyKills = 0, friendlyHits = 0 }
        result[seat] = {
            seat = seat,
            userid = self.roomInfo.playerids[seat],
            team = self.logic and self.logic:teamOf(seat) or (seat - 1),
            enemyKills = s.enemyKills,
            friendlyHits = s.friendlyHits,
            rank = s.rank or 0,
        }
    end
    return result
end

--[[
    构造对局结算数据：按队伍分组，包含每座位战绩/积分/名次，以及时长与胜利队伍
]]
function Room:buildBattleResult()
    local stats = self:getBattleStats()
    local teamMap = {}
    local teams = {}
    for _, seat in ipairs(self.seats) do
        local s = stats[seat]
        if s then
            local team = s.team
            local group = teamMap[team]
            if not group then
                group = { team = team, seats = {} }
                teamMap[team] = group
                teams[#teams + 1] = group
            end
            group.seats[#group.seats + 1] = {
                seat = s.seat,
                userid = s.userid or 0,
                enemyKills = s.enemyKills or 0,
                friendlyHits = s.friendlyHits or 0,
                score = config.SETTLEMENT_SCORE_PER_SEAT or 1,
                rank = s.rank or 0,
            }
        end
    end
    table.sort(teams, function(a, b) return a.team < b.team end)
    local winTeam = self.logic and self.logic:getWinTeam()
    if winTeam == nil then
        winTeam = -1
    end
    local startTime = self.roomInfo.gameStartTime or 0
    local endTime = os.time()
    local gameTime = startTime > 0 and math.max(0, endTime - startTime) or 0
    return {
        gameTime = gameTime,
        winTeam = winTeam,
        teams = teams,
    }
end

--[[
    向所有客户端推送对局结算（wss battleResult）
]]
function Room:sendBattleResult()
    if not self.logic or not self.send_request then
        return nil
    end
    self.logic:finalizeRanks()
    local result = self:buildBattleResult()
    self.battleResult = result
    self:sendToAllClient("battleResult", result)
    log.info("%s battleResult winTeam=%s gameTime=%ds teams=%d", self:getRoomLogTag(),
        tostring(result.winTeam), result.gameTime, #result.teams)
    return result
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

        for _, seat in ipairs(self.seats) do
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

        -- UDP 可能丢包：开局后前 15 帧重复下发 GAME_START，确保客户端能收到开局通知
        if self.gameStartPacket and self.frame <= 15 then
            for _, gateName in ipairs(FRAME_GATES) do
                local gate = skynet.localname(gateName)
                if gate then
                    skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, self.gameStartPacket)
                end
            end
        end

        -- 同一帧广播给所有在线的帧网关（UDP / WebSocket 各一份）
        local packet = proto.packFrame(self.frame, entries)
        for _, gateName in ipairs(FRAME_GATES) do
            local gate = skynet.localname(gateName)
            if gate then
                skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, packet)
            end
        end

        -- 权威快照；状态哈希随快照一起下发（间隔见 config.SNAPSHOT_EVERY_FRAMES）
        if self.frame % SNAPSHOT_EVERY_FRAMES == 0 then
            local snapPacket = proto.packSnapshot(snapshot, self.logic:hash())
            self.latestSnapshotPacket = snapPacket
            for _, gateName in ipairs(FRAME_GATES) do
                local gate = skynet.localname(gateName)
                if gate then
                    skynet.send(gate, "lua", "broadcast", self.roomInfo.roomid, snapPacket)
                end
            end
        end

        self.inputs[self.frame] = nil

        -- 胜负判定：场上只剩一支队伍存活就结束本局（直接关房，不通知客户端）
        if self.teamCount > 1 and self.logic:aliveTeamCount() <= 1 then
            self.logic:finalizeRanks()
            self:sendBattleResult()
            log.info("%s 只剩一支队伍存活，结束房间 frame=%d", self:getRoomLogTag(), self.frame)
            self:roomEnd(config.ROOM_END_FLAG.GAME_END)
            return
        end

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

    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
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
    log.info("%s Room20001 players init=%d robots=%d seats=%s", self:getRoomLogTag(), #self.seats, robotCnt, UTILS.tableToString(self.seats))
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
    if not seat or not self.seatSet[seat] then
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

-- 兼容 wss 连接路径：只记录连接 fd，对局开始由所有客户端 clientReady 后触发
function Room:connectGame(userid, client_fd)
    return BaseRoom.connectGame(self, userid, client_fd)
end

-- 房间结束
function Room:roomEnd(code)
    -- 幂等：结算和超时可能同时触发
    if self.roomInfo.roomStatus == config.ROOM_STATUS.END then
        return
    end
    -- 终局补全存活座位名次（并列第 1），供结算读取
    if self.logic then
        self.logic:finalizeRanks()
    end
    self.waitToken = (self.waitToken or 0) + 1
    self.running = false
    self.roomInfo.roomStatus = config.ROOM_STATUS.END

    -- 关闭帧网关里的房间（UDP / WebSocket 各一份）
    for _, gateName in ipairs(FRAME_GATES) do
        local gate = skynet.localname(gateName)
        if gate then
            skynet.send(gate, "lua", "closeRoom", self.roomInfo.roomid)
        end
    end

    -- 通知客户端房间结束（wss 控制通道；帧同步通道随后会被关掉）
    self:sendToAllClient("roomEnd", { code = code })

    -- 玩家状态回大厅（与 privateRoom 的 roomEnd 一致），否则 user 表里一直停在房间里
    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
        if userid and not self:isRobotByUserid(userid) then
            self:setUserStatus(userid, self.gConfig.USER_STATUS.ONLINE, 0, 0, "", 0, "")
        end
    end

    -- 通知游戏管理器销毁房间：清掉 allGames 里的注册，并让 games/server 发 stop 给本服务
    -- 直接 self:destroy() 会留下 allGames 的脏注册（checkHaveRoom 仍为 true）
    if self.gameManager then
        skynet.send(self.gameManager, "lua", "destroyGame", self.roomInfo.gameid, self.roomInfo.roomid)
    else
        self:destroy()
    end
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
function Room:getSnapshotPacket()
    if not self.logic then
        return nil
    end
    return proto.packSnapshot(self.logic:snapshot(), self.logic:hash())
end

function CMD.getInitPackets()
    if not roomInstance then
        return {}
    end
    local list = { roomInstance.mapPacket, roomInstance.spawnPacket, roomInstance.configPacket }
    -- 已开局后才连进来的客户端，补发 GAME_START；等待阶段的客户端等广播
    if roomInstance.roomInfo.roomStatus == config.ROOM_STATUS.START and roomInstance.gameStartPacket then
        list[#list + 1] = roomInstance.gameStartPacket
    end
    list[#list + 1] = roomInstance:getSnapshotPacket()
    return list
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
    return roomInstance:getSnapshotPacket()
end

function CMD.getUdpEndpoint()
    if not roomInstance then
        return nil
    end
    local url = roomInstance.roomInfo.udpUrl
    if not url or url == "" then
        return nil
    end
    return { url = url }
end

-- 返回浏览器端帧同步端点（WebSocket 地址），未配置时为 nil
function CMD.getFrameEndpoint()
    if not roomInstance then
        return nil
    end
    local url = roomInstance.roomInfo.frameWsUrl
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

-- 客户端请求（wss 进房后的控制消息）
-- 推送房间内玩家信息（wss 控制通道，带 seat 便于客户端按座位对应）
-- 与 10002/10003 的 BaseRoom:sendPlayerInfo 保持一致，额外补 seat 字段
function Room:sendPlayerInfos(userid)
    local infos = {}
    for _, seat in ipairs(self.seats) do
        local pid = self.roomInfo.playerids[seat]
        if pid and self.players[pid] then
            local player = self.players[pid]
            local info = UTILS.deepcopy(player.info) or {}
            info.userid = pid
            info.status = player.status
            info.cp = player.cp or 0
            info.seat = seat
            table.insert(infos, info)
        end
    end
    self:sendToOneClient(userid, "playerInfos", { infos = infos })
    log.info("%s sendPlayerInfos userid=%d count=%d", self:getRoomLogTag(), userid, #infos)
end

local REQUEST = {}

-- 客户端进游戏区后上报 ready：回帧同步端点（URL 形式）
function REQUEST:clientReady(userid, args)
    if not roomInstance then
        return { code = 0, udpUrl = "", frameWsUrl = "" }
    end
    log.info("%s clientReady userid=%d udp=%s ws=%s", roomInstance:getRoomLogTag(), userid,
        tostring(roomInstance.roomInfo.udpUrl), tostring(roomInstance.roomInfo.frameWsUrl))
    roomInstance:onClientReady(userid)
    return {
        code = 1,
        udpUrl = roomInstance.roomInfo.udpUrl or "",
        frameWsUrl = roomInstance.roomInfo.frameWsUrl or "",
    }
end

-- 客户端请求分发
local function request(fd, name, args, response)
    if not roomInstance then
        log.error("Room20001 request error: roomInstance not initialized")
        return
    end
    local userid = roomInstance:getUseridByFd(fd)
    if not userid then
        log.error("%s request fd %d not found userid", roomInstance:getRoomLogTag(), fd)
        return
    end
    local func = REQUEST[name]
    if not func then
        log.error("%s request method %s not found", roomInstance:getRoomLogTag(), name)
        return
    end
    local res = func(REQUEST, userid, args)
    if response and res then
        return response(res)
    end
end

-- 注册客户端协议：wsGameGate 把客户端包转发到房间的 PTYPE_CLIENT
skynet.register_protocol {
    name = "client",
    id = skynet.PTYPE_CLIENT,
    unpack = function (msg, sz)
        local str = skynet.tostring(msg, sz)
        if roomInstance and roomInstance.host then
            return roomInstance.host:dispatch(str, sz)
        end
        return nil
    end,
    dispatch = function (fd, _, type, ...)
        log.info("%s room dispatch fd %d, type %s", roomInstance:getRoomLogTag(), fd, type)
        skynet.ignoreret()
        if type == "REQUEST" then
            local ok, result = pcall(request, fd, ...)
            if ok then
                if result and roomInstance then
                    roomInstance:send_package(fd, result)
                end
            else
                log.error("%s %s", roomInstance:getRoomLogTag(), result)
            end
        else
            log.error("Room20001 unsupported client type %s", tostring(type))
        end
    end
}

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
