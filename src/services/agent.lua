-- agent.lua
-- 玩家代理服务，负责与客户端通信、处理玩家请求、心跳、状态和匹配等
local skynet = require "skynet"
local sprotoloader = require "sprotoloader"
local log = require "log"
local cjson = require "cjson"
local WATCHDOG
local gate
local host
local CMD = {}
local REQUEST = {}
local client_fd
local userid = 0
local svrMatch = CONFIG.CLUSTER_SVR_NAME.MATCH
local svrActivity = CONFIG.CLUSTER_SVR_NAME.ACTIVITY
local svrUser = CONFIG.CLUSTER_SVR_NAME.USER
local svrGame = CONFIG.CLUSTER_SVR_NAME.GAME
local svrPrivateRoom = CONFIG.CLUSTER_SVR_NAME.PRIVATE_ROOM

-- 发送数据包给客户端
local function send_package(pack)
	skynet.call(gate, "lua", "send", client_fd, pack)
end

-- 请求用户状态
local function userStatus(userid)
	local status = call(svrUser, "userStatus", userid)
	log.info("userStatus %s", cjson.encode(status))

	if status.roomid ~= 0 then
		local b = callTo(status.addr, "game1", "checkHaveRoom", status.gameid, status.roomid)
		if not b then
			status.gameid = 0
			status.roomid = 0
			status.shortRoomid = 0
			status.addr = ""
			status.status = CONFIG.USER_STATUS.ONLINE

			send(svrUser, "setUserStatus", userid, status.status, status.gameid, status.roomid, "", status.shortRoomid)
		end
	end

	status.roomid = tostring(status.roomid)
	return status
end

-- region REQUEST表：客户端请求处理
-- 获取用户数据
function REQUEST:userData(args)
	return call(svrUser, "userData", args.userid)
end

-- 获取用户财富

function REQUEST:userRiches(args)
	local richType, richNums = call(svrUser, "userRiches", userid)
	return {
		richType = richType,
		richNums = richNums,
	}
end

-- 获取用户状态
function REQUEST:userStatus(args)
	return userStatus(userid)
end

-- 匹配加入
function REQUEST:matchJoin(args)
	local status = userStatus(userid)
	if status and status.gameid > 0 and status.roomid ~= "" then
		return {
			code = 0,
			msg = "已经在游戏中",
			gameid = status.gameid,
			roomid = status.roomid,
			shortRoomid = status
				.shortRoomid,
			addr = status.addr,
			gatewayUrl = status.gatewayUrl
		}
	end

	return call(svrMatch, "matchJoin", userid, args.gameid, args.queueid)
end

-- 匹配离开
function REQUEST:matchLeave(args)
	return call(svrMatch, "matchLeave", userid, args.gameid, args.queueid)
end

-- 匹配确认
function REQUEST:matchOnSure(args)
	return call(svrMatch, "matchOnSure", userid, args.id, args.sure)
end

-- 匹配测试开始
function REQUEST:matchTestStart(args)
	return call(svrMatch, "startTest")
end

-- 匹配测试停止

function REQUEST:matchTestStop(args)
	return call(svrMatch, "stopTest")
end

-- 调用活动服函数
function REQUEST:callActivityFunc(args)
	return call(svrActivity, "clientCall", args.moduleName, args.funcName, userid, cjson.decode(args.args))
end

-- 获取用户奖励公告
function REQUEST:getAwardNotice(args)
	local res = {
		list = call(svrUser, "getAwardNotice", userid) or {}
	}
	return res
end

-- 设置用户奖励公告已读
function REQUEST:setAwardNoticeRead(args)
	call(svrUser, "setAwardNoticeRead", args.id)
end

-- 更新用户昵称和头像
function REQUEST:updateUserNameAndHeadurl(args)
	call(svrUser, "updateUserNameAndHeadurl", userid, args.nickname, args.headurl)
	return { code = 1 }
end

-- 创建房间
-- 取房间节点的帧同步端点；失败只返回空表，不影响建房/进房
local function roomEndpoints(addr, gameid, roomid)
	if not addr or addr == "" then
		return {}
	end
	local ok, ep = pcall(callTo, addr, "game1", "getRoomEndpoints", gameid, roomid)
	if ok and type(ep) == "table" then
		return ep
	end
	return {}
end

function REQUEST:createPrivateRoom(args)
	local status = userStatus(userid)
	if status and status.gameid > 0 and status.roomid ~= "" then
		-- 已在房间：顺带把该房间的帧同步端点取回来
		local ep = {}
		if status.addr and status.addr ~= "" then
			ep = roomEndpoints(status.addr, status.gameid, status.roomid)
		end
		return {
			code = 0,
			msg = "已经在游戏中",
			gameid = status.gameid,
			roomid = status.roomid,
			shortRoomid = status
				.shortRoomid,
			addr = status.addr,
			gatewayUrl = status.gatewayUrl,
			udpUrl = ep.udpUrl or "",
			frameWsUrl = ep.frameWsUrl or "",
		}
	end

	log.info("createPrivateRoom %s", args.rule)
	local roomid, addr, shortRoomid, gatewayUrl = call(svrPrivateRoom, "createPrivateRoom", userid, args.gameid,
		args.rule)
	-- 房间所在节点的帧同步端点，随创建结果一起下发
	local ep = roomEndpoints(addr, args.gameid, roomid)
	if not roomid then
		return { code = 0, msg = "创建失败" }
	end
	return {
		roomid = tostring(roomid),
		addr = addr,
		shortRoomid = shortRoomid,
		gameid = args.gameid,
		rule = args.rule,
		gatewayUrl = gatewayUrl,
		udpUrl = ep.udpUrl or "",
		frameWsUrl = ep.frameWsUrl or "",
		code = 1,
		msg = "创建成功"
	}
end

-- 加入房间

function REQUEST:joinPrivateRoom(args)
	local status = userStatus(userid)
	if status and status.gameid > 0 and status.roomid ~= "" then
		-- 已在房间：顺带把该房间的帧同步端点取回来
		local ep = {}
		if status.addr and status.addr ~= "" then
			ep = roomEndpoints(status.addr, status.gameid, status.roomid)
		end
		return {
			code = 0,
			msg = "已经在游戏中",
			gameid = status.gameid,
			roomid = status.roomid,
			shortRoomid = status
				.shortRoomid,
			addr = status.addr,
			gatewayUrl = status.gatewayUrl,
			udpUrl = ep.udpUrl or "",
			frameWsUrl = ep.frameWsUrl or "",
		}
	end

	local info = call(svrPrivateRoom, "joinPrivateRoom", userid, args.shortRoomid)
	if not info then
		return { code = 0, msg = "房间不存在" }
	else
		log.info("joinPrivateRoom %s", UTILS.tableToString(info))
		if info.gameid == 0 or info.addr == "" or info.roomid == 0 then
			return { code = 0, msg = "房间不存在" }
		end
		local b, msg = callTo(info.addr, "game1", "joinPrivateRoom", info.gameid, info.roomid, userid)
		if not b then
			return { code = 0, msg = msg }
		else
			local ep = roomEndpoints(info.addr, info.gameid, info.roomid)
			return {
				code = 1,
				msg = "加入成功",
				roomid = tostring(info.roomid),
				gameid = info.gameid,
				addr = info.addr,
				gatewayUrl = info.gatewayUrl,
				udpUrl = ep.udpUrl or "",
				frameWsUrl = ep.frameWsUrl or "",
				shortRoomid = info.shortRoomid,
				rule = info.rule
			}
		end
	end
end

-- 获取用户游戏记录
function REQUEST:userGameRecord(args)
	return call(svrUser, "getUserGameRecords", args.userid, args.gameid)
end

-- 注销账号
function REQUEST:revokeAcc(args)
	return call(svrUser, "revokeAcc", userid, args.loginType)
end

-- 取消注销账号
function REQUEST:cancelRevokeAcc(args)
	return call(svrUser, "cancelRevokeAcc", userid)
end

-- 本地游戏使用道具
function REQUEST:localGameUseProps(args)
	return call(svrUser, "useProps", userid, args.richType, args.richNums)
end

-- 获取用户能量
function REQUEST:userEnergy(args)
	return call(svrUser, "userEnergy", userid)
end

-- 增减用户能量
function REQUEST:userEnergyChange(args)
    return call(svrUser, "userEnergyChange", userid, args.change, args.type, args.strData)
end

-- 获取章节关卡数据
function REQUEST:getChallengeChapterData(args)
    return call(svrUser, "getChallengeChapterData", userid, args.chapter)
end

-- 获取当前章节关卡数据
function REQUEST:getCurChallengeChapterData(args)
    return call(svrUser, "getCurChallengeChapterData", userid)
end

-- 更新关卡数据
function REQUEST:updateChallengeLevelData(args)
    return call(svrUser, "updateChallengeLevelData", userid, args.chapter, args.level, args.score, args.stars, args.nextChapter, args.nextLevel)
end

-- 获取总星星数与各章节星星数
function REQUEST:getUserStars(args)
    return call(svrUser, "getUserStars", userid)
end

-- 客户端请求分发
local function request(name, args, response)
	assert(REQUEST[name])
	local r = REQUEST[name](REQUEST, args)
	if response then
		return response(r)
	end
end

-- 注册客户端协议，处理客户端消息
skynet.register_protocol {
	name = "client",
	id = skynet.PTYPE_CLIENT,
	unpack = function(msg, sz)
		--log.info("agent unpack msg %s, sz %d", type(msg), sz)
		local str = skynet.tostring(msg, sz)
		return host:dispatch(str, sz)
	end,
	dispatch = function(fd, _, type, ...)
		--log.info("agent dispatch fd %d, type %s", fd, type)
		assert(fd == client_fd) -- 只能处理自己的fd
		skynet.ignoreret() -- session是fd，不需要返回
		if type == "REQUEST" then
			local ok, result = pcall(request, ...)
			if ok then
				if result then
					send_package(result)
				end
			else
				local name = ...
				log.error(name .. " " .. result)
			end
		else
			assert(type == "RESPONSE")
			error "This example doesn't support request client"
		end
	end
}
------------------------------------------------------------------------------------------------------------

-- region CMD表：服务内部命令处理
------------------------------------------------------------------------------------------------------------
-- 启动agent服务，初始化协议和心跳检测
function CMD.start(conf)
	local fd = conf.client
	gate = conf.gate
	WATCHDOG = conf.watchdog
	client_fd = fd
	userid = conf.userid
	-- slot 1,2 set at main.lua
	host = sprotoloader.load(1):host "package"

	skynet.send(gate, "lua", "forward", fd, skynet.self())
	local name = skynet.getenv("clusterName")
	local svrDB = skynet.localname(CONFIG.SVR_NAME.DB)
	local redisKey = string.format(CONFIG.KEY_REDIS.GATE_AGENT, userid)
	skynet.send(svrDB, "lua", "dbRedis", "set", redisKey, name, 86400 * 3)


	local send_request = host:attach(sprotoloader.load(2))
	send_package(send_request("agentReady", { time = os.time() }, 1))

	-- 可以重构
	-- local status = call(svrUser, "userStatus", userid)
	-- send(svrUser, "setUserStatus", userid, status.status or CONFIG.USER_STATUS.ONLINE, status.gameid or 0, status.roomid or 0, status.addr or "")
end

-- 断开连接，清理状态
function CMD.disconnect()
	log.info("agent disconnect")
	skynet.exit()
end

------------------------------------------------------------------------------------------------------------

-- 启动服务，分发命令
skynet.start(function()
	skynet.dispatch("lua", function(_, _, command, ...)
		local f = CMD[command]
		if f then
			skynet.ret(skynet.pack(f(...)))
		end
	end)
end)
