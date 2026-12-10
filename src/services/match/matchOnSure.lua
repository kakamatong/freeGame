local skynet = require "skynet"
local log = require "log"
local gConfig = CONFIG
local waitingOnSure = {}
local onSureIndex = 1
local matchOnSure = {}
local svrRobot = gConfig.CLUSTER_SVR_NAME.ROBOT
local svrUser = gConfig.CLUSTER_SVR_NAME.USER
local svrGame = gConfig.CLUSTER_SVR_NAME.GAME
local matchConfig = require("match.matchConfig")
local send_request = nil
local svrDB = nil

local function getDB()
    if not svrDB then
        svrDB = skynet.localname(CONFIG.SVR_NAME.DB)
    end
    return svrDB
end

local function sendRequest(name, data)
    if not send_request then
        local sprotoloader = require "sprotoloader"
        local host = sprotoloader.load(1):host "package"
        send_request = host:attach(sprotoloader.load(2))
    end
    return send_request(name, data, 1)
end

local function sendSvrMsg(userid,xyName, data)
	local pack = sendRequest(xyName, data)
    local name = skynet.call(getDB(), "lua", "dbRedis", "get", string.format(CONFIG.KEY_REDIS.GATE_AGENT, userid))
    if name and name ~= "" then
        sendTo(name, "gate1","sendSvrMsg", userid, pack)
    end
end

local function setUserStatus(userid, status, gameid, roomid, addr, gatewayUrl)
    send(svrUser, "setUserStatus", userid, status, gameid, roomid, addr, 0, gatewayUrl)
end

-- 创建游戏
local function createMatchGameRoom(gameid, playerids, gameData)
    local roomid,addr,shortRoomid,gatewayUrl = call(svrGame, "createMatchGameRoom", gameid, playerids, gameData)
    log.info("createMatchGameRoom %d %s %d %s", roomid, addr, shortRoomid, gatewayUrl)
    return roomid,addr,gatewayUrl
end

local function returnRobot( userids)
    send(svrRobot, "returnRobots", userids)
end

local function isRobot(userid, robots)
    for i, v in ipairs(robots) do
        if v == userid then
            return true
        end
    end
    return false
end

local function createOnSureItem(gameid, queueid, playerids, data)
    local readys = {}
    
    if data.robots then
        for _,v in pairs(data.robots) do
            table.insert(readys, v)
        end
    end
    
    -- 获取配置中的确认时间
    local config = matchConfig.get(gameid, queueid)
    local confirmTime = config.confirmTime or matchConfig.default.confirmTime
    
    local timeNow = os.time()
    onSureIndex = onSureIndex + 1
    local item = {
        gameid = gameid,
        queueid = queueid,
        playerids = playerids,
        data = data,
        readys = readys,
        cancels = {},
        createTime = timeNow,
        endTime = timeNow + confirmTime,
        id = onSureIndex
    }
    table.insert(waitingOnSure, item)
    return item
end

local function destroyOnSureItem(index, msg)
    local item = waitingOnSure[index]
    table.remove(waitingOnSure, index)

    for _, y in ipairs(item.playerids) do
        --setUserStatus(v, gConfig.USER_STATUS.MATCHING, 0, 0)
        if item.data.robots and isRobot(y, item.data.robots) then
            --setUserStatus(y, gConfig.USER_STATUS.MATCHING, 0, 0)
        else
            sendSvrMsg(y, "matchOnSureFail", {code = 0, msg = msg})
        end
    end
    if item.data.robots then
        returnRobot(item.data.robots)
    end
end

local function onSureSuccess(index, item)
    log.info("onSureSuccess %d", index)
    table.remove(waitingOnSure, index)
    return createMatchGameRoom(item.gameid, item.playerids, item.data)
end

local function getOnSureItem(id)
    for i, v in ipairs(waitingOnSure) do
        if v.id == id then
            return i,v
        end
    end
end

local function sendMatchOnSure(item)
    if not item or not item.playerids then
        return
    end

    local robots = item.data.robots
    for _,v in pairs(item.playerids) do
        if robots and isRobot(v, robots) then
            
        else
            sendSvrMsg(v, "matchOnSure", item)
        end
    end
end

-----------------------------------------------------------------------------------
function matchOnSure.checkOnSure()
    local timeNow = os.time()
    for i, v in ipairs(waitingOnSure) do
        if #v.readys == #v.playerids then
            --matchSuccess(item.gameid, item.queueid, item.playerids[1], item.playerids[2])
            local roomid,addr,gatewayUrl = onSureSuccess(i, v)
            i = i - 1
            if roomid then
                -- 房间所在节点的帧同步端点：UDP 与 WebSocket 各一份，直接随 gameRoomReady 下发
                -- 端点只是附加信息，取失败也不能影响开局
                local okEp, ep = pcall(callTo, addr, "game1", "getRoomEndpoints", v.gameid, roomid)
                if not okEp or type(ep) ~= "table" then
                    ep = {}
                end
                for _, userid in ipairs(v.playerids) do
                    setUserStatus(userid, gConfig.USER_STATUS.GAMEING, v.gameid, roomid, addr, gatewayUrl)
                    if v.data.robots and isRobot(userid, v.data.robots) then
                    else
                        sendSvrMsg(userid, "gameRoomReady", {
                            roomid = tostring(roomid),
                            gameid = v.gameid,
                            addr = addr,
                            gatewayUrl = gatewayUrl,
                            udpUrl = ep.udpUrl or "",
                            frameWsUrl = ep.frameWsUrl or "",
                        })
                    end
                end
            else
                log.error("matchOnSure onSureSuccess roomid is nil")
            end
        else
            if timeNow >= v.endTime then
                destroyOnSureItem(i, "游戏等待确认超时")
                i = i - 1
            end
        end
    end
end

function matchOnSure.onSure(userid, id, sure)
    log.info("matchOnSure onSure %s %s %s", userid, id, sure)
    local index,item = getOnSureItem(id)
    if not item then
        return {code = 0, msg = "游戏不存在"}
    end
    -- if item.playerids[1] ~= userid then
    --     return {code = 0, msg = "游戏不匹配"}
    -- end
    for _, value in pairs(item.readys) do
        if value == userid then
            log.warn("matchOnSure onSure agreed %d %d", userid, id)
            return {code = 0, msg = "已同意"}
        end
    end
    if sure then
        --matchSuccess(item.gameid, item.queueid, item.playerids[1], item.playerids[2])
        table.insert(item.readys, userid)
        sendMatchOnSure(item)
        return {code = 1, msg = "成功"}
    else
        log.info("match fail %d", userid)
        destroyOnSureItem(index, "玩家拒绝")
        return {code = 1, msg = "拒绝成功"}
    end
end

-- 开始超时
function matchOnSure.startOnSure(gameid, queueid, playerids, data)
    log.info("matchOnSure startOnSure %d %d %s", gameid, queueid, UTILS.tableToString(data))
    local item = createOnSureItem(gameid, queueid, playerids, data)
    sendMatchOnSure(item)
end

return matchOnSure