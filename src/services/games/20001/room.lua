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
local cjson = require "cjson"
local BaseRoom = require "games.baseRoom"
local PrivateRoom = require "games.privateRoom"
local config = require "games.20001.config"
local Logic = require "games.20001.logic"
local proto = require "games.20001.proto"
local Map = require "games.20001.map"
local Scoring = require "games.20001.scoring"
local weekRank = require "weekRank"

-- 帧同步网关列表：微信走 UDP，浏览器走 WebSocket，房间帧需要同时广播到两侧
local FRAME_GATES = { ".udpGate", ".wsFrameGate" }

-- 快照下发间隔（帧），由配置决定，便于按带宽整体降频
local SNAPSHOT_EVERY_FRAMES = math.max(1, math.floor(tonumber(config.SNAPSHOT_EVERY_FRAMES) or 3))

local Room = {}
setmetatable(Room, { __index = PrivateRoom })
Room.__index = Room

local roomInstance = nil

-- 构造函数
function Room:new()
    local obj = PrivateRoom:new()
    setmetatable(obj, self)
    obj.config = config
    return obj
end

-- 重新构建活跃座位列表（好友房可能有空座位）
function Room:_refreshSeats()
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
end

-- 初始化私人房规则与队伍信息
function Room:_initPrivateRoom(data)
    local rule = self.roomInfo.privateRule or {}
    local teamMode = rule.teamMode
    local mode = config.PRIVATE_TEAM_MODES[teamMode]
    if not mode then
        teamMode = "1v1"
        mode = config.PRIVATE_TEAM_MODES[teamMode]
    end

    -- 1v1 模式允许 2/3/4/6 人自由混战，每人一队（队号 0~N-1）
    local playerCnt = mode.playerCnt
    local teamCount = mode.teamCount
    local teamSize = mode.teamSize
    if mode.dynamicPlayerCnt then
        local pc = math.floor(tonumber(rule.playerCnt) or 2)
        if not config.PRIVATE_1V1_PLAYER_COUNTS[pc] then
            pc = 2
        end
        playerCnt = pc
        teamCount = pc
        teamSize = 1
    end

    local playNum = math.floor(tonumber(rule.playNum) or 3)
    if not config.PRIVATE_PLAY_NUMS[playNum] then
        playNum = 3
    end
    local bulletCount = math.floor(tonumber(rule.bulletCount) or config.GAME_PARAMS.BULLET_COUNT or 5)
    bulletCount = math.max(config.PRIVATE_BULLET_MIN or 1,
        math.min(config.PRIVATE_BULLET_MAX or 10, bulletCount))
    local friendlyFire = true
    local ff = rule.friendlyFire
    if ff == false or ff == 0 or ff == "0" then
        friendlyFire = false
    end

    self.privateRuleNormalized = {
        teamMode = teamMode,
        playerCnt = playerCnt,
        playNum = playNum,
        bulletCount = bulletCount,
        friendlyFire = friendlyFire and 1 or 0,
    }
    self.roomInfo.privateRule = self.privateRuleNormalized
    self.roomInfo.teamMode = teamMode
    self.roomInfo.providedMode = mode
    self.roomInfo.playNum = playNum
    self.roomInfo.playerNum = playerCnt
    self.roomInfo.nowPlayerNum = #self.seats
    self.roomInfo.playedCnt = 0
    self.roomInfo.record = {}
    self.roomInfo.mode = { maxCnt = playNum, playerCnt = playerCnt }
    self.roomInfo.roomStatus = config.ROOM_STATUS.WAITTING_CONNECT
    self.roomInfo.gameStartTime = 0
    self.roomInfo.roomWaitingConnectTime = config.PRIVATE_ROOM_WAIT_TIMEOUT or 7200
    self.roomInfo.roomGameTime = config.PRIVATE_ROOM_ROUND_TIME or config.ROOM_GAME_TIME
    self.roomInfo.udpUrl = data.udpUrl
    self.roomInfo.frameWsUrl = data.frameWsUrl

    self.teamCount = teamCount
    self.teamCapacity = teamSize
    self.teamFlags = {}
    self.roomInfo.teamFlags = self.teamFlags
    self.totalStats = {}
    self.totalTeamWins = {}
    self.readySeats = {}
    self.readyCount = 0
    self.idleSince = os.time()

    for _, seat in ipairs(self.seats) do
        self.teamFlags[seat] = self:_pickAutoTeam()
        self:_ensureTotalStats(seat)
    end

    self.mapSeed = data.mapSeed
    self:_prepareRoundState(self.mapSeed)
    self:startPrivateTimeoutTimer()
    log.info("%s Room20001 private init mode=%s players=%d/%d playNum=%d bullet=%d friendlyFire=%s shortRoomid=%s",
        self:getRoomLogTag(), teamMode, self.roomInfo.nowPlayerNum, self.roomInfo.playerNum,
        playNum, bulletCount, tostring(friendlyFire), tostring(self.roomInfo.shortRoomid))
end

-- 自动分配队伍：选人数最少且未满的队伍
function Room:_pickAutoTeam()
    local counts = {}
    for _, team in pairs(self.teamFlags or {}) do
        counts[team] = (counts[team] or 0) + 1
    end
    local bestTeam, bestCount
    for team = 0, (self.teamCount or 1) - 1 do
        local cnt = counts[team] or 0
        if cnt < (self.teamCapacity or 99) then
            if not bestTeam or cnt < bestCount then
                bestTeam = team
                bestCount = cnt
            end
        end
    end
    return bestTeam or 0
end

-- 初始化座位总分统计
function Room:_ensureTotalStats(seat)
    if not self.totalStats then
        self.totalStats = {}
    end
    if not self.totalStats[seat] then
        self.totalStats[seat] = {
            win = 0,
            lose = 0,
            draw = 0,
            enemyKills = 0,
            friendlyHits = 0,
            score = 0,
        }
    end
    return self.totalStats[seat]
end

-- 构建一局的对局状态：出生点 + 玩法参数 + 权威 Logic
function Room:_prepareRoundState(seed)
    -- 出生点：每个真实座位一个格子，随机但由服务端统一下发，保证各端一致
    local picked = Map.pickSpawns(#self.seats, config.MAP_COLS, config.MAP_ROWS, seed)
    self.spawns = {}
    for i, seat in ipairs(self.seats) do
        local cell = picked[i]
        self.spawns[#self.spawns + 1] = { seat = seat, row = cell.row, col = cell.col }
    end
    self.spawnPacket = proto.packSpawn(self.spawns)

    local params = {}
    for k, v in pairs(config.GAME_PARAMS) do
        params[k] = v
    end
    if self:isPrivateRoom() and self.privateRuleNormalized then
        params.BULLET_COUNT = self.privateRuleNormalized.bulletCount
        params.FRIENDLY_FIRE = self.privateRuleNormalized.friendlyFire ~= 0
    end
    self.roundParams = params
    self.configPacket = proto.packGameConfig(params, self.teamFlags)

    self.logic = Logic.new({
        roomid = self.roomInfo.roomid,
        map = self.mapData,
        spawns = self.spawns,
        params = params,
        teamFlags = self.teamFlags,
        maxHp = params.TANK_HP or 1,
        friendlyFire = params.FRIENDLY_FIRE ~= false,
    })
    self.latestSnapshotPacket = proto.packSnapshot(self.logic:snapshot(), self.logic:hash())
end

-- 初始化房间
function Room:init(data)
    PrivateRoom.init(self, data)
    self.scoringMatch = Scoring.new(config.SCORING and config.SCORING.MATCH or {})

    -- 活跃座位：好友房可能出现空位（如 4 人房只坐 1、3 号位），不能按连续 1..N 处理
    self:_refreshSeats()
    self.roomInfo.nowPlayerNum = #self.seats

    -- 加载 sproto 协议：客户端进游戏区后要用 clientReady 取帧同步端点
    self:loadSproto()

    self.frame = 0
    self.inputs = {}       -- frame -> { [seat] = { buttons, aim, flags } }
    self.lastInputs = {}   -- seat -> 最近一次输入
    self.running = false

    -- 地图：当前用硬编码测试图验证绘制链路，之后替换为关卡表 / Map.generate(seed)
    self.mapData = Map.createTest()
    self.mapPacket = proto.packMap(self.mapData)

    if self:isPrivateRoom() then
        self:_initPrivateRoom(data)
        return
    end

    self.roomInfo.playerNum = #self.seats
    -- 匹配成功后先进入等待阶段，等所有客户端 clientReady 再开始对局
    self.roomInfo.roomStatus = config.ROOM_STATUS.WAITTING_CONNECT
    self.roomInfo.gameStartTime = 0
    self.roomInfo.roomGameTime = config.ROOM_GAME_TIME
    self.roomInfo.waitReadyTime = math.max(1, math.floor(tonumber(data.waitReadyTime) or config.ROOM_WAIT_READY_TIME or 15))
    self.roomInfo.roomWaitingConnectTime = self.roomInfo.waitReadyTime

    -- 帧同步端点由 games/server 从 clusterConfig 透传，统一 URL 形式
    self.roomInfo.udpUrl = data.udpUrl
    self.roomInfo.frameWsUrl = data.frameWsUrl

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
    self.teamFlags = teamFlags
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

    self:_prepareRoundState(data.mapSeed)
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
    if self:isPrivateRoom() then
        local readySeats = {}
        local totalCount = 0
        for _, seat in ipairs(self.seats) do
            local userid = self.roomInfo.playerids[seat]
            local player = userid and self.players[userid]
            -- 房主用「开始游戏」按钮，不需要单独准备；准备统计只算普通玩家
            if userid and userid ~= self.roomInfo.owner then
                totalCount = totalCount + 1
                if player and player.status == config.PLAYER_STATUS.READY then
                    readySeats[#readySeats + 1] = seat
                end
            end
        end
        return {
            readyCount = #readySeats,
            totalCount = totalCount,
            readySeats = readySeats,
            remainTime = 0,
        }
    end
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
    私人房空闲超时检查：等待/局间长时间无人准备或房主断网后最终解散
]]
function Room:startPrivateTimeoutTimer()
    self.privateTimerToken = (self.privateTimerToken or 0) + 1
    local token = self.privateTimerToken
    local function check()
        if self.privateTimerToken ~= token then
            return
        end
        if self.roomInfo.roomStatus == config.ROOM_STATUS.END then
            return
        end
        if self:isPrivateRoom() then
            local status = self.roomInfo.roomStatus
            if status == config.ROOM_STATUS.WAITTING_CONNECT or status == config.ROOM_STATUS.HALFTIME then
                local idle = os.time() - (self.idleSince or self.roomInfo.createRoomTime or os.time())
                if idle >= (self.roomInfo.roomWaitingConnectTime or 7200) then
                    log.info("%s 私人房等待超时 idle=%ds，解散房间", self:getRoomLogTag(), idle)
                    self:roomEnd(config.ROOM_END_FLAG.OUT_TIME_WAITING)
                    return
                end
            end
        end
        skynet.timeout(1000, check)
    end
    skynet.timeout(1000, check)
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
    if self:isPrivateRoom() then
        return self:startPrivateRound()
    end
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
    -- 通过 wss 通知所有客户端开局，客户端收到后才连接 UDP / 帧 WebSocket
    self:sendToAllClient("gameStart", {
        startFrame = self.frame,
        startTime = self.roomInfo.gameStartTime,
    })
    self:startLoop()
end

--[[
    私人房开始下一局：累加局数、重置帧状态、广播 gameStart
]]
function Room:startPrivateRound()
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT and
        self.roomInfo.roomStatus ~= config.ROOM_STATUS.HALFTIME then
        return false
    end
    self.roomInfo.roomStatus = config.ROOM_STATUS.START
    self.roomInfo.playedCnt = (self.roomInfo.playedCnt or 0) + 1
    self.roomInfo.gameStartTime = os.time()
    self.idleSince = os.time()
    self.readySeats = {}
    self.readyCount = 0
    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
        local player = userid and self.players[userid]
        if player then
            player.status = config.PLAYER_STATUS.PLAYING
        end
    end

    -- 每局单独结算，重置上一局的计分标志
    self._matchScoringDone = false
    local seed = (self.mapSeed or os.time()) + (self.roomInfo.playedCnt - 1) * 7919
    self:_prepareRoundState(seed)
    self.frame = 0
    self.inputs = {}
    self.lastInputs = {}
    log.info("%s 私人房第%d/%d局开始", self:getRoomLogTag(),
        self.roomInfo.playedCnt, self.roomInfo.mode and self.roomInfo.mode.maxCnt or 0)
    self:sendToAllClient("roomInfo", self:buildRoomInfoPayload())
    self:sendToAllClient("gameStart", {
        startFrame = 0,
        startTime = self.roomInfo.gameStartTime,
        roundNum = self.roomInfo.playedCnt,
    })
    self:sendAllPrivateInfo()
    self:startLoop()
    return true
end

--[[
    客户端 clientReady 处理：标记座位 ready、广播状态、全部就绪则开始
]]
function Room:onClientReady(userid)
    if self:isPrivateRoom() then
        local seat = self:getPlayerSeat(userid)
        local player = self.players[userid]
        if not seat or not player then
            return
        end
        local status = self.roomInfo.roomStatus
        if status == config.ROOM_STATUS.WAITTING_CONNECT or status == config.ROOM_STATUS.HALFTIME then
            player.status = config.PLAYER_STATUS.ONLINE
        elseif status == config.ROOM_STATUS.START then
            player.status = config.PLAYER_STATUS.PLAYING
        end
        -- 进房时先广播的是 LOADING；clientReady 后要把 ONLINE/PLAYING 状态同步给其他玩家
        self:broadcastPlayerStatus(userid, player.status)
        self:broadcastReadyStatus()
        self:sendRoomInfo(userid)
        self:sendPlayerInfos(userid)
        self:sendPrivateInfo(userid)
        self:sendToOneClient(userid, "teamInfo", self:getTeamInfoPayload())
        self:sendToOneClient(userid, "readyStatus", self:getReadyStatusPayload())
        if status == config.ROOM_STATUS.START then
            self:sendToOneClient(userid, "gameStart", {
                startFrame = self.frame,
                startTime = self.roomInfo.gameStartTime or 0,
                roundNum = self.roomInfo.playedCnt or 0,
            })
        end
        -- 重连时若投票解散仍在进行，补发投票界面数据
        if self.voteDisbandInfo and self.voteDisbandInfo.inProgress then
            self:sendVoteDisbandStart(userid)
            self:broadcastVoteDisbandUpdate()
        end
        return
    end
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
    elseif self.roomInfo.roomStatus == config.ROOM_STATUS.START then
        -- 匹配房断线重连：补发 gameStart，客户端收到后才重新连接帧同步
        local player = self.players[userid]
        if player then
            player.status = config.PLAYER_STATUS.PLAYING
        end
        self:sendPlayerInfos(userid)
        self:sendToOneClient(userid, "gameStart", {
            startFrame = self.frame,
            startTime = self.roomInfo.gameStartTime or 0,
        })
        return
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
function Room:buildBattleResult(winTeam)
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
                totalScore = 0,
                scoreDelta = 0,
                rank = s.rank or 0,
            }
        end
    end
    table.sort(teams, function(a, b) return a.team < b.team end)
    if winTeam == nil and self.logic then
        winTeam = self.logic:getWinTeam()
    end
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
function Room:sendBattleResult(winTeam)
    if not self.logic or not self.send_request then
        return nil
    end
    self.logic:finalizeRanks()
    local result = self:buildBattleResult(winTeam)
    self:_applyMatchScoring(result)
    self.battleResult = result
    self:sendToAllClient("battleResult", result)
    log.info("%s battleResult winTeam=%s gameTime=%ds teams=%d", self:getRoomLogTag(),
        tostring(result.winTeam), result.gameTime, #result.teams)
    return result
end

--[[
    结算计分：读取当前 COMBAT_POWER 并写回
    匹配房用匹配场规则；好友房用独立规则（胜方=总人数+击毁数，负方=击毁数）
    周榜只写匹配房（见 _writeMatchWeekRank）
]]
function Room:_applyMatchScoring(result)
    if not (self:isMatchRoom() or self:isPrivateRoom()) or not result or self._matchScoringDone then
        return result
    end
    local playerScores = {}
    for _, seat in ipairs(self.seats) do
        local uid = self.roomInfo.playerids[seat]
        local player = uid and self.players[uid]
        local cp = player and tonumber(player.cp) or 0
        if cp < 0 then cp = 0 end
        playerScores[seat] = cp
    end
    local scoreResults
    local scoringName = "匹配"
    if self:isPrivateRoom() then
        scoreResults = self.scoringMatch:calculateFriendScore(playerScores, result)
        scoringName = "好友房"
    else
        scoreResults = self.scoringMatch:calculateMatchScore(playerScores, result)
    end
    for _, group in ipairs(result.teams or {}) do
        for _, s in ipairs(group.seats or {}) do
            local r = scoreResults[s.seat]
            if r then
                s.score = r.delta
                s.scoreDelta = r.delta
                s.totalScore = r.newScore
                local uid = s.userid
                local player = uid and self.players[uid]
                if player then
                    player.cp = r.newScore
                end
                if uid and uid > 0 and not self:isRobotByUserid(uid) and r.delta ~= 0 then
                    local ok, err = pcall(skynet.call, self.svrDB, "lua", "db", "addUserRiches", uid,
                        CONFIG.RICH_TYPE.COMBAT_POWER, r.delta)
                    if not ok then
                        log.error("%s %s计分写库失败 userid=%d err=%s", self:getRoomLogTag(), scoringName, uid, tostring(err))
                    end
                end
                log.info("%s %s计分 seat=%d old=%d delta=%d new=%d base=%d kill=%d rank=%s",
                    self:getRoomLogTag(), scoringName, s.seat, r.oldScore, r.delta, r.newScore, r.baseDelta, r.killBonus, tostring(r.rank))
            end
        end
    end
    self._matchScoringDone = true
    self:_writeMatchWeekRank()
    return result
end

--[[
    匹配模式周排行榜：本周打过匹配对局的玩家按当前总分入榜（只写匹配房）
    榜单 key 与 read 接口（activity/starRank.lua gameid=WEEK_RANK_ID）一致
]]
function Room:_writeMatchWeekRank()
    if not self:isMatchRoom() or self._matchWeekRankWritten then
        return
    end
    self._matchWeekRankWritten = true
    local rankKey = weekRank.key(config.WEEK_RANK_ID or 20001, os.time())
    for _, seat in ipairs(self.seats) do
        local uid = self.roomInfo.playerids[seat]
        if uid and uid > 0 and not self:isRobotByUserid(uid) then
            local player = self.players[uid]
            local score = player and tonumber(player.cp) or 0
            local ok, err = pcall(function()
                skynet.call(self.svrDB, "lua", "dbRedis", "zadd", rankKey, score, uid)
                local ttl = skynet.call(self.svrDB, "lua", "dbRedis", "ttl", rankKey)
                if ttl and ttl < 0 then
                    skynet.call(self.svrDB, "lua", "dbRedis", "expire", rankKey, weekRank.KEEP_SECONDS)
                end
            end)
            if not ok then
                log.warn("%s 匹配周榜写入失败 userid=%d err=%s", self:getRoomLogTag(), uid, tostring(err))
            else
                log.info("%s 匹配周榜写入 rankKey=%s userid=%d score=%d", self:getRoomLogTag(), rankKey, uid, score)
            end
        end
    end
end

--[[
    累加单局战绩到私人房总战绩：小局胜负/平 + 总击毁 + 总误伤
]]
function Room:_accumulateTotalStats(result)
    if not result then
        return
    end
    local winTeam = result.winTeam
    if winTeam and winTeam ~= -1 then
        self.totalTeamWins = self.totalTeamWins or {}
        self.totalTeamWins[winTeam] = (self.totalTeamWins[winTeam] or 0) + 1
    end
    for _, group in ipairs(result.teams or {}) do
        for _, s in ipairs(group.seats or {}) do
            local total = self:_ensureTotalStats(s.seat)
            total.enemyKills = total.enemyKills + (s.enemyKills or 0)
            total.friendlyHits = total.friendlyHits + (s.friendlyHits or 0)
            total.score = total.score + (s.score or 0)
            if winTeam == -1 then
                total.draw = total.draw + 1
            elseif group.team == winTeam then
                total.win = total.win + 1
            else
                total.lose = total.lose + 1
            end
        end
    end
end

--[[
    结束当前单局：结算本局、切 HALFTIME 或最终销毁房间
]]
function Room:finishRound(winTeam, code)
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.START then
        return
    end
    self.running = false
    self.lastInputs = {}

    local result = self:sendBattleResult(winTeam)
    self:_accumulateTotalStats(result)

    -- 关闭本房帧网关会话，下一局客户端重新 HELLO 拿新地图/快照
    for _, gateName in ipairs(FRAME_GATES) do
        local gate = skynet.localname(gateName)
        if gate then
            skynet.send(gate, "lua", "closeRoom", self.roomInfo.roomid)
        end
    end

    local maxCnt = self.roomInfo.mode and self.roomInfo.mode.maxCnt or 1
    if self.roomInfo.playedCnt < maxCnt then
        self.roomInfo.roomStatus = config.ROOM_STATUS.HALFTIME
        self.idleSince = os.time()
        self.readySeats = {}
        self.readyCount = 0
        for _, seat in ipairs(self.seats) do
            local userid = self.roomInfo.playerids[seat]
            local player = userid and self.players[userid]
            if player then
                player.status = config.PLAYER_STATUS.ONLINE
                self:broadcastPlayerStatus(userid, player.status)
            end
        end
        self:sendToAllClient("roomInfo", self:buildRoomInfoPayload())
        self:sendAllPrivateInfo()
        self:broadcastReadyStatus()
        log.info("%s 第%d/%d局结束，进入局间等待", self:getRoomLogTag(),
            self.roomInfo.playedCnt, maxCnt)
    else
        log.info("%s 第%d/%d局结束，房间结算", self:getRoomLogTag(), self.roomInfo.playedCnt, maxCnt)
        self:roomEnd(code or config.ROOM_END_FLAG.GAME_END)
    end
end

--[[
    私人房大结算：下发统一玩家列表（队伍/头像昵称/总积分/总击毁/总误伤/排名）
    以及每队总胜场与最终获胜队伍
]]
function Room:sendTotalResult()
    local players = {}
    local teamScores = {}
    local teamSet = {}
    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
        if userid then
            local total = self:_ensureTotalStats(seat)
            local player = self.players[userid]
            local info = (player and player.info) or {}
            local team = self:teamOfSeat(seat)
            teamSet[team] = true
            local score = total.score or 0
            teamScores[team] = (teamScores[team] or 0) + score
            players[#players + 1] = {
                seat = seat,
                userid = userid,
                team = team,
                nickname = info.nickname or "",
                headurl = info.headurl or "",
                win = total.win or 0,
                lose = total.lose or 0,
                draw = total.draw or 0,
                enemyKills = total.enemyKills or 0,
                friendlyHits = total.friendlyHits or 0,
                score = score,
                rank = 0,
            }
        end
    end
    table.sort(players, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        if a.enemyKills ~= b.enemyKills then
            return a.enemyKills > b.enemyKills
        end
        return a.seat < b.seat
    end)
    for index, player in ipairs(players) do
        player.rank = index
    end

    local teamResults = {}
    for team in pairs(teamSet) do
        teamResults[#teamResults + 1] = {
            team = team,
            winCnt = self.totalTeamWins and self.totalTeamWins[team] or 0,
        }
    end
    table.sort(teamResults, function(a, b)
        return a.team < b.team
    end)

    -- 最终获胜队伍：总胜场最多；胜场相同按队伍总积分；仍相同取队号小的
    local winTeam = -1
    local bestWins = 0
    local bestScore = -1
    for _, teamResult in ipairs(teamResults) do
        local teamScore = teamScores[teamResult.team] or 0
        if teamResult.winCnt > bestWins or
            (teamResult.winCnt == bestWins and teamResult.winCnt > 0 and
                (teamScore > bestScore or (teamScore == bestScore and (winTeam < 0 or teamResult.team < winTeam)))) then
            winTeam = teamResult.team
            bestWins = teamResult.winCnt
            bestScore = teamScore
        end
    end

    local data = {
        winTeam = winTeam,
        playCnt = self.roomInfo.playedCnt or 0,
        maxCnt = self.roomInfo.mode and self.roomInfo.mode.maxCnt or 0,
        teamResults = teamResults,
        players = players,
    }
    self:sendToAllClient("totalResult", data)
    log.info("%s totalResult winTeam=%s playCnt=%d maxCnt=%d players=%d teams=%d", self:getRoomLogTag(),
        tostring(winTeam), data.playCnt, data.maxCnt, #players, #teamResults)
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
            if self:isPrivateRoom() then
                log.info("%s 只剩一支队伍存活，结束本局 frame=%d", self:getRoomLogTag(), self.frame)
                self:finishRound(nil, config.ROOM_END_FLAG.GAME_END)
            else
                self.logic:finalizeRanks()
                self:sendBattleResult()
                log.info("%s 只剩一支队伍存活，结束房间 frame=%d", self:getRoomLogTag(), self.frame)
                self:roomEnd(config.ROOM_END_FLAG.GAME_END)
            end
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
function Room:_initPrivateRoomPlayers(data)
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

    for seat, userid in pairs(self.roomInfo.playerids or {}) do
        local s = math.floor(tonumber(seat) or 0)
        if userid and userid ~= 0 and s > 0 then
            local bRobot = isRobot(userid)
            local status = config.PLAYER_STATUS.LOADING
            if bRobot then
                status = config.PLAYER_STATUS.READY
                robotCnt = robotCnt + 1
            else
                self:setUserStatus(userid, self.gConfig.USER_STATUS.GAMEING, self.roomInfo.gameid,
                    self.roomInfo.roomid, self.roomInfo.addr, self.roomInfo.shortRoomid, self.roomInfo.gatewayUrl)
            end
            local cp = 0
            if gameData.rate and not self:isPrivateRoom() then
                cp = gameData.rate[s] or 0
            elseif self.svrDB then
                local ok, rices = pcall(skynet.call, self.svrDB, "lua", "db", "getUserRichesByType", userid,
                    CONFIG.RICH_TYPE.COMBAT_POWER)
                if ok and rices then
                    cp = rices.richNums or 0
                end
            end
            self:checkUserInfo(userid, s, status, bRobot, cp)
        end
    end

    self.roomInfo.robotCnt = robotCnt
    log.info("%s Room20001 players init=%d robots=%d", self:getRoomLogTag(), #(self.seats or {}), robotCnt)
end

--[[
    UDP HELLO：确认玩家在本房间，返回座位
    @param userid number 玩家 ID
    @param token string 一次性 token（骨架阶段暂时忽略）
    @return boolean, number
]]
function Room:udpHello(userid, token)
    -- 等待阶段未开局：拒绝所有帧同步连接（UDP / 帧 WebSocket）
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.START then
        return false, 0, 0
    end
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
    if self:isPrivateRoom() then
        self.privateTimerToken = (self.privateTimerToken or 0) + 1
        self.running = false
        if self.logic then
            self.logic:finalizeRanks()
        end
        for _, gateName in ipairs(FRAME_GATES) do
            local gate = skynet.localname(gateName)
            if gate then
                skynet.send(gate, "lua", "closeRoom", self.roomInfo.roomid)
            end
        end
        -- 复用 PrivateRoom 的结算/清短房间号/通知销毁流程
        PrivateRoom.roomEnd(self, code)
        return
    end
    -- 终局补全存活座位名次（并列第 1），供结算读取
    if self.logic then
        self.logic:finalizeRanks()
    end
    -- 匹配房超时/平局没有 battleResult，也要把本周参与玩家按当前总分写入周榜
    if code == config.ROOM_END_FLAG.OUT_TIME_PLAYING then
        self:_writeMatchWeekRank()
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
    self.privateTimerToken = (self.privateTimerToken or 0) + 1
    if self:isPrivateRoom() then
        return PrivateRoom.stop(self)
    end
    self:destroy()
end

-- ==================== 私人房流程 ====================

-- 房间超时：匹配房沿用 BaseRoom；私人房单局超时按平局结束本局
function Room:checkRoomTimeout()
    if not self:isPrivateRoom() then
        return BaseRoom.checkRoomTimeout(self)
    end
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.START then
        return
    end
    local timeout = self.roomInfo.roomGameTime or config.PRIVATE_ROOM_ROUND_TIME or 600
    if os.time() - (self.roomInfo.gameStartTime or os.time()) >= timeout then
        log.info("%s 单局超时，按平局结束本局", self:getRoomLogTag())
        self:finishRound(-1, config.ROOM_END_FLAG.OUT_TIME_PLAYING)
    end
end

-- wss 断开：私人房只标离线，不结算不解散；房主断网也走这里，等重连或超时解散
function Room:socketClose(fd)
    local userid = self:getUseridByFd(fd)
    if not userid or not self.players[userid] then
        return
    end
    if not self:isPrivateRoom() then
        return BaseRoom.socketClose(self, fd)
    end
    local player = self.players[userid]
    player.clientFd = nil
    if self.roomInfo.roomStatus == config.ROOM_STATUS.WAITTING_CONNECT then
        player.status = config.PLAYER_STATUS.LOADING
    else
        player.status = config.PLAYER_STATUS.OFFLINE
    end
    self:broadcastPlayerStatus(userid, player.status)
    self:broadcastReadyStatus()
end

-- 取座位当前队伍
function Room:teamOfSeat(seat)
    if self.teamFlags and self.teamFlags[seat] ~= nil then
        return self.teamFlags[seat]
    end
    if self.logic then
        return self.logic:teamOf(seat)
    end
    return math.max(0, seat - 1)
end

-- 队伍信息推送内容（供 teamInfo 协议使用）
function Room:getTeamInfoPayload()
    local seats = {}
    for _, seat in ipairs(self.seats) do
        local userid = self.roomInfo.playerids[seat]
        if userid then
            seats[#seats + 1] = {
                seat = seat,
                userid = userid,
                team = self:teamOfSeat(seat),
            }
        end
    end
    return { teamCount = self.teamCount or 0, seats = seats }
end

-- 广播队伍调整信息，客户端收到后刷新队伍界面
function Room:broadcastTeamInfo()
    if self:isPrivateRoom() then
        self:sendToAllClient("teamInfo", self:getTeamInfoPayload())
    end
end

-- 房间信息推送内容
function Room:buildRoomInfoPayload()
    local playerids = {}
    for seat = 1, (self.roomInfo.playerNum or 0) do
        local pid = self.roomInfo.playerids[seat]
        if pid then
            playerids[#playerids + 1] = pid
        end
    end
    local gameData = self.roomInfo.gameData or {}
    return {
        gameid = self.roomInfo.gameid,
        roomid = self.roomInfo.roomid,
        playerids = playerids,
        gameData = cjson.encode(gameData),
        shortRoomid = self.roomInfo.shortRoomid or 0,
        owner = self.roomInfo.owner or 0,
        playerNum = self.roomInfo.playerNum or 0,
        nowPlayerNum = self.roomInfo.nowPlayerNum or #self.seats,
        roomStatus = self.roomInfo.roomStatus or 0,
        playNum = self.roomInfo.playNum or 0,
        playedCnt = self.roomInfo.playedCnt or 0,
        rule = gameData.rule or "{}",
    }
end

function Room:sendRoomInfo(userid)
    self:sendToOneClient(userid, "roomInfo", self:buildRoomInfoPayload())
end

-- 玩家信息推送内容（带 seat/team）
function Room:buildPlayerInfosPayload()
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
            info.team = self:teamOfSeat(seat)
            infos[#infos + 1] = info
        end
    end
    return infos
end

-- 广播完整房间状态（进人/离开/准备变化等）
function Room:broadcastPrivateState()
    self:sendToAllClient("roomInfo", self:buildRoomInfoPayload())
    self:sendToAllClient("playerInfos", { infos = self:buildPlayerInfosPayload() })
    self:sendToAllClient("teamInfo", self:getTeamInfoPayload())
    self:sendAllPrivateInfo()
    self:broadcastReadyStatus()
end

-- 玩家加入私人房
function Room:joinPrivateRoom(userid)
    if not self:isPrivateRoom() then
        return false, "非私人房间"
    end
    if self.roomInfo.roomStatus == config.ROOM_STATUS.START or
        self.roomInfo.roomStatus == config.ROOM_STATUS.END or
        self.roomInfo.roomStatus == config.ROOM_STATUS.HALFTIME then
        return false, "游戏已开始"
    end
    for _, pid in pairs(self.roomInfo.playerids or {}) do
        if pid == userid then
            return true
        end
    end
    if self.roomInfo.nowPlayerNum >= self.roomInfo.playerNum then
        return false, "人已满"
    end
    local seat = self:dispatchSeat()
    if not seat then
        return false, "分配座位错误"
    end
    self.roomInfo.playerids[seat] = userid
    self:_refreshSeats()
    self.roomInfo.nowPlayerNum = #self.seats
    self.teamFlags[seat] = self:_pickAutoTeam()
    self.roomInfo.teamFlags = self.teamFlags
    self:_ensureTotalStats(seat)
    self:setUserStatus(userid, self.gConfig.USER_STATUS.GAMEING, self.roomInfo.gameid,
        self.roomInfo.roomid, self.roomInfo.addr, self.roomInfo.shortRoomid, self.roomInfo.gatewayUrl)
    local cp = 0
    if self.svrDB then
        local ok, rices = pcall(skynet.call, self.svrDB, "lua", "db", "getUserRichesByType", userid,
            CONFIG.RICH_TYPE.COMBAT_POWER)
        if ok and rices then
            cp = rices.richNums or 0
        end
    end
    self:checkUserInfo(userid, seat, self.config.PLAYER_STATUS.LOADING, false, cp)
    self.idleSince = os.time()
    self:onPlayerJoin(userid)
    return true
end

-- 玩家进入通知：全量广播房间/队伍信息
function Room:onPlayerJoin(userid)
    self:broadcastPrivateState()
end

-- 玩家离开处理（非房主）
function Room:playerLeave(userid)
    local player = self.players[userid]
    if not player then
        return
    end
    local seat = player.seat
    self.roomInfo.playerids[seat] = nil
    self.players[userid] = nil
    if self.teamFlags then
        self.teamFlags[seat] = nil
    end
    if self.totalStats then
        self.totalStats[seat] = nil
    end
    self:_refreshSeats()
    self.roomInfo.nowPlayerNum = #self.seats
    self:setUserStatus(userid, self.gConfig.USER_STATUS.ONLINE, 0, 0, "", 0, "")
    self:sendToAllClient("playerLeave", { userid = userid, seat = seat })
    self:broadcastPrivateState()
end

-- 离开房间：房主离开直接解散；普通玩家仅等待/局间可离开
function Room:leaveRoom(userid)
    if not self:isPrivateRoom() then
        return { code = 0, msg = "非私人房间" }
    end
    if self:isOwner(userid) then
        self:roomEnd(config.ROOM_END_FLAG.OWNER_DISBAND)
        return { code = 1, msg = "房间已解散" }
    end
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT and
        self.roomInfo.roomStatus ~= config.ROOM_STATUS.HALFTIME then
        return { code = 0, msg = "游戏已开始，无法离开" }
    end
    self:playerLeave(userid)
    return { code = 1, msg = "离开成功" }
end

-- 玩家准备/取消准备（仅私人房）
function Room:gameReady(userid, ready)
    if not self:isPrivateRoom() then
        return { code = 0, msg = "非私人房间" }
    end
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT and
        self.roomInfo.roomStatus ~= config.ROOM_STATUS.HALFTIME then
        return { code = 0, msg = "当前阶段不能准备" }
    end
    local player = self.players[userid]
    if not player then
        return { code = 0, msg = "玩家不存在" }
    end
    if ready == 1 then
        player.status = config.PLAYER_STATUS.READY
    elseif ready == 0 then
        player.status = config.PLAYER_STATUS.ONLINE
    else
        return { code = 0, msg = "准备参数错误" }
    end
    self.idleSince = os.time()
    self:broadcastPlayerStatus(userid, player.status)
    self:broadcastReadyStatus()
    return { code = 1, msg = ready == 1 and "准备成功" or "取消准备成功" }
end

-- 房主开局：满员且全员准备后才允许
function Room:ownerStartGame(userid)
    if not self:isPrivateRoom() then
        return { code = 0, msg = "非私人房间" }
    end
    if not self:isOwner(userid) then
        return { code = 0, msg = "只有房主可以开始游戏" }
    end
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT and
        self.roomInfo.roomStatus ~= config.ROOM_STATUS.HALFTIME then
        return { code = 0, msg = "当前阶段不能开始游戏" }
    end
    if self.roomInfo.nowPlayerNum < self.roomInfo.playerNum then
        return { code = 0, msg = "人数不足" }
    end
    for _, seat in ipairs(self.seats) do
        local uid = self.roomInfo.playerids[seat]
        local p = uid and self.players[uid]
        -- 房主显示的是开始按钮，不要求房主 gameReady
        if uid ~= self.roomInfo.owner and (not p or p.status ~= config.PLAYER_STATUS.READY) then
            return { code = 0, msg = "有玩家尚未准备" }
        end
    end
    self:startPrivateRound()
    return { code = 1, msg = "游戏开始" }
end

-- 玩家换队：只允许玩家自换，并广播 teamInfo 通知客户端刷新队伍界面
function Room:changeTeam(userid, team)
    if not self:isPrivateRoom() then
        return { code = 0, msg = "非私人房间" }
    end
    if self.roomInfo.roomStatus ~= config.ROOM_STATUS.WAITTING_CONNECT and
        self.roomInfo.roomStatus ~= config.ROOM_STATUS.HALFTIME then
        return { code = 0, msg = "游戏进行中不能换队" }
    end
    local target = math.floor(tonumber(team) or -1)
    if target < 0 or target >= (self.teamCount or 0) then
        return { code = 0, msg = "队伍不存在" }
    end
    local seat = self:getPlayerSeat(userid)
    if not seat then
        return { code = 0, msg = "玩家不在房间中" }
    end
    if self.teamFlags[seat] == target then
        return { code = 1, msg = "已在目标队伍" }
    end
    local cnt = 0
    for s, t in pairs(self.teamFlags) do
        if s ~= seat and t == target then
            cnt = cnt + 1
        end
    end
    if cnt >= (self.teamCapacity or 0) then
        return { code = 0, msg = "队伍已满" }
    end
    self.teamFlags[seat] = target
    self.roomInfo.teamFlags = self.teamFlags
    local player = self.players[userid]
    if player then
        player.status = config.PLAYER_STATUS.ONLINE
        self:broadcastPlayerStatus(userid, player.status)
    end
    self.idleSince = os.time()
    self:broadcastTeamInfo()
    self:sendToAllClient("playerInfos", { infos = self:buildPlayerInfosPayload() })
    self:broadcastReadyStatus()
    return { code = 1, msg = "换队成功" }
end

-- 房主解散房间（专用解散协议）
function Room:dissolveRoom(userid)
    if not self:isPrivateRoom() then
        return { code = 0, msg = "非私人房间" }
    end
    if not self:isOwner(userid) then
        return { code = 0, msg = "只有房主可以解散房间" }
    end
    self:roomEnd(config.ROOM_END_FLAG.OWNER_DISBAND)
    return { code = 1, msg = "解散成功" }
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

-- 加入私人房
function CMD.joinPrivateRoom(userid)
    if roomInstance then
        return roomInstance:joinPrivateRoom(userid)
    end
    return false, "房间未初始化"
end

-- wss 连接关闭
function CMD.socketClose(fd)
    if roomInstance then
        roomInstance:socketClose(fd)
    end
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
    return { roomInstance.mapPacket, roomInstance.spawnPacket, roomInstance.configPacket, roomInstance:getSnapshotPacket() }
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
    local infos = self:buildPlayerInfosPayload()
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

-- 私人房：玩家准备/取消准备
function REQUEST:gameReady(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:gameReady(userid, args and args.ready)
end

-- 私人房：房主开局
function REQUEST:ownerStartGame(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:ownerStartGame(userid)
end

-- 私人房：离开房间（房主调用等同解散）
function REQUEST:leaveRoom(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:leaveRoom(userid)
end

-- 私人房：换队（仅自己）
function REQUEST:changeTeam(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:changeTeam(userid, args and args.team)
end

-- 私人房：房主专用解散协议
function REQUEST:dissolveRoom(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:dissolveRoom(userid)
end

-- 私人房：发起投票解散（基类 PrivateRoom 实现）
function REQUEST:voteDisbandRoom(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:voteDisbandRoom(userid, args and args.reason or "")
end

-- 私人房：投票响应（基类 PrivateRoom 实现）
function REQUEST:voteDisbandResponse(userid, args)
    if not roomInstance then
        return { code = 0, msg = "房间未初始化" }
    end
    return roomInstance:voteDisbandResponse(userid, args and args.voteId, args and args.agree)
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
