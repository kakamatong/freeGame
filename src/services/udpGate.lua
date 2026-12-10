--[[
    udpGate.lua
    坦克大战 UDP 网关（骨架版）

    职责：
      1. 在游戏节点上监听一个 UDP 端口
      2. 用 sid 维护应用层会话（UDP 无连接，靠会话表）
      3. HELLO 时向房间服确认玩家身份，之后按 sid 转发输入
      4. 提供 broadcast 接口，供房间服向同房所有会话下发帧

    设计约束：
      - 不跑游戏逻辑，不做帧推进，只做会话、鉴权入口、转发
      - 控制消息仍走现有 wss，UDP 只承载战斗输入与帧广播
      - 会话超时 15 秒，超时通知房间服做托管
]]

local skynet = require "skynet"
require "skynet.manager"
local socket = require "skynet.socket"
local log = require "log"
local proto = require "frameSync.wire"

local CMD = {}

local fd = nil
local running = false
local peers = {}       -- sid -> peer
local rooms = {}       -- roomid -> { [sid] = true }
local userSid = {}     -- userid -> sid（同一玩家重复 HELLO 时替换旧会话）

local SESSION_TIMEOUT = 1500 -- skynet.now 单位是 1/100 秒，15 秒
local SEQ_WINDOW = 64        -- seq 滑动窗口大小
local SEQ_MOD = 4294967296   -- 2^32
local SEQ_HALF = 2147483648  -- 2^31，用于无符号序号的新旧比较

local function now()
    return skynet.now()
end

--[[
    生成 8 字节会话 ID
    说明：骨架阶段先用 math.random；正式环境应换成安全随机源。
]]
local function newSid()
    local t = {}
    for i = 1, 8 do
        t[i] = string.char(math.random(0, 255))
    end
    return table.concat(t)
end

--[[
    发送一个 UDP 包
    @param addr string skynet 回调返回的 opaque 地址
    @param packet string 完整二进制包
]]
local function send(addr, packet)
    if not fd or not addr then
        return
    end
    local ok, err = pcall(socket.sendto, fd, addr, packet)
    if not ok then
        log.error("udpGate send error: %s", tostring(err))
    end
end

--[[
    移除会话
    @param sid string 会话 ID
    @param notify boolean 是否通知房间服（超时/主动退出为 true，重连替换为 false）
]]
local function removePeer(sid, notify)
    local p = peers[sid]
    if not p then
        return
    end
    peers[sid] = nil

    local set = rooms[p.roomid]
    if set then
        set[sid] = nil
        if next(set) == nil then
            rooms[p.roomid] = nil
        end
    end

    if userSid[p.userid] == sid then
        userSid[p.userid] = nil
    end

    if notify and p.room then
        skynet.send(p.room, "lua", "udpTimeout", sid, p.userid)
    end

    log.info("udpGate remove sid=%s userid=%s roomid=%s notify=%s",
        tostring(sid), tostring(p.userid), tostring(p.roomid), tostring(notify))
end

--[[
    查找房间服务地址
    @return 房间服务地址或 nil
]]
local function findRoom(gameid, roomid)
    local games = skynet.localname(CONFIG.SVR_NAME.GAMES)
    if not games then
        return nil
    end
    local ok, room = pcall(skynet.call, games, "lua", "getGame", gameid, roomid)
    if not ok then
        log.error("udpGate getGame error: %s", tostring(room))
        return nil
    end
    return room
end

--[[
    处理 HELLO：校验玩家是否在房间里，创建会话
]]
local function onHello(addr, payload)
    local gameid, roomid, userid, token = proto.unpackHello(payload)
    if not gameid or not roomid or not userid then
        log.warn("udpGate bad hello from %s", tostring(addr))
        return
    end

    local room = findRoom(gameid, roomid)
    if not room then
        log.warn("udpGate hello room not found gameid=%s roomid=%s", tostring(gameid), tostring(roomid))
        return
    end

    local ok, accepted, seat, frame = pcall(skynet.call, room, "lua", "udpHello", userid, token)
    if not ok or not accepted then
        log.warn("udpGate hello rejected userid=%s roomid=%s err=%s",
            tostring(userid), tostring(roomid), tostring(accepted))
        return
    end

    -- 同一玩家重复 HELLO：旧会话直接替换，不触发房间超时
    local oldSid = userSid[userid]
    if oldSid then
        removePeer(oldSid, false)
    end

    local sid = newSid()
    peers[sid] = {
        sid = sid,
        userid = userid,
        gameid = gameid,
        roomid = roomid,
        room = room,
        seat = seat or 0,
        addr = addr,
        last = now(),
        seqHighest = nil,  -- 已收到的最大 seq
        seqWindow = {},    -- seq % SEQ_WINDOW -> seq，64 槽滑动窗口
    }
    userSid[userid] = sid
    rooms[roomid] = rooms[roomid] or {}
    rooms[roomid][sid] = true

    send(addr, proto.packHelloAck(sid, seat or 0, frame or 0, 1000))

    -- 会话已登记，向房间要初始化数据（地图、出生点等）并单发给该客户端；
    -- 房间此时才广播的话，这个 sid 还收不到
    local okInit, initPackets = pcall(skynet.call, room, "lua", "getInitPackets")
    if okInit and type(initPackets) == "table" then
        for _, packet in ipairs(initPackets) do
            if packet then
                send(addr, packet)
            end
        end
    end

    log.info("udpGate hello ok sid=%s userid=%s gameid=%s roomid=%s seat=%s",
        tostring(sid), tostring(userid), tostring(gameid), tostring(roomid), tostring(seat))
end

--[[
    64 槽滑动窗口去重
    规则：
      - 比 seqHighest 新：直接接受，并推进窗口
      - 比 seqHighest 旧：只有落在最近 64 个序号内、且槽里不是同一个 seq 才接受
      - 重复、过老（落后 >= 64）一律丢弃
    说明：
      - 用 seq % 64 作为槽位，不依赖 64 位位图，Lua 5.1+ / 5.4 都能跑
      - 序号按 2^32 取模比较，兼容客户端 seq 回绕
]]
local function acceptSeq(p, seq)
    local w = p.seqWindow
    if p.seqHighest == nil then
        p.seqHighest = seq
        w[seq % SEQ_WINDOW] = seq
        return true
    end

    local delta = (seq - p.seqHighest) % SEQ_MOD
    if delta == 0 then
        return false
    end

    if delta < SEQ_HALF then
        -- 新包：推进最高水位
        p.seqHighest = seq
        w[seq % SEQ_WINDOW] = seq
        return true
    end

    -- 旧包：只接受窗口内且未见过的序号
    local back = (p.seqHighest - seq) % SEQ_MOD
    if back >= SEQ_WINDOW then
        return false
    end
    local slot = seq % SEQ_WINDOW
    if w[slot] == seq then
        return false
    end
    w[slot] = seq
    return true
end

--[[
    UDP 包入口
    @param msg string 原始包
    @param addr string opaque 地址
]]
local function onPacket(msg, addr)
    local cmd, sid, seq, payload = proto.unpackHeader(msg)
    if not cmd then
        return
    end

    if cmd == proto.CMD.HELLO then
        onHello(addr, payload)
        return
    end

    local p = peers[sid]
    if not p then
        return
    end
    if not acceptSeq(p, seq) then
        return
    end

    -- NAT 重绑定 / WiFi 切 4G：地址会变，sid 不变，收到合法包就跟更新
    p.addr = addr
    p.last = now()

    if cmd == proto.CMD.INPUT then
        skynet.send(p.room, "lua", "udpInput", sid, p.userid, p.seat, payload)
    elseif cmd == proto.CMD.PING then
        send(addr, proto.packHeader(proto.CMD.PONG, sid, seq) .. (payload or ""))
    elseif cmd == proto.CMD.BYE then
        removePeer(sid, true)
    elseif cmd == proto.CMD.SNAPSHOT_REQ then
        local ok, packet = pcall(skynet.call, p.room, "lua", "getLatestSnapshotPacket")
        if ok and packet then
            send(addr, packet)
        end
    end
end

--[[
    超时清扫：每秒一次
]]
local function sweep()
    if not running then
        return
    end
    local t = now()
    for sid, p in pairs(peers) do
        if t - p.last > SESSION_TIMEOUT then
            removePeer(sid, true)
        end
    end
    skynet.timeout(100, sweep)
end

--[[
    启动 UDP 监听
    @param conf table { host, port }
    @return boolean 是否启动成功
]]
function CMD.start(conf)
    if running then
        return true
    end
    conf = conf or {}
    local host = conf.host or "0.0.0.0"
    local port = tonumber(conf.port) or 0
    if port <= 0 then
        log.warn("udpGate start skipped: invalid port")
        return false
    end

    math.randomseed(os.time() + now())

    local ok, err = pcall(function()
        fd = socket.udp_listen(host, port, onPacket)
    end)
    if not ok or not fd then
        log.error("udpGate listen %s:%s failed: %s", tostring(host), tostring(port), tostring(err))
        return false
    end

    skynet.register(".udpGate")
    running = true
    log.info("udpGate listen %s:%s fd=%s", tostring(host), tostring(port), tostring(fd))
    skynet.timeout(100, sweep)
    return true
end

--[[
    广播帧给同房所有会话
    @param roomid number 房间 ID
    @param packet string 完整二进制包
]]
function CMD.broadcast(roomid, packet)
    local set = rooms[roomid]
    if not set then
        return
    end
    for sid in pairs(set) do
        local p = peers[sid]
        if p then
            send(p.addr, packet)
        end
    end
end

--[[
    房间销毁时清理该房所有会话
]]
function CMD.closeRoom(roomid)
    local set = rooms[roomid]
    if not set then
        return
    end
    local sids = {}
    for sid in pairs(set) do
        sids[#sids + 1] = sid
    end
    for _, sid in ipairs(sids) do
        removePeer(sid, false)
    end
    rooms[roomid] = nil
end

--[[
    调试/监控：返回当前会话数
]]
function CMD.stats()
    local n = 0
    for _ in pairs(peers) do
        n = n + 1
    end
    local r = 0
    for _ in pairs(rooms) do
        r = r + 1
    end
    return { peers = n, rooms = r }
end

skynet.start(function()
    skynet.dispatch("lua", function(session, source, cmd, ...)
        local f = CMD[cmd]
        if not f then
            return
        end
        -- 保留全部返回值，便于统计/调试接口扩展
        local results = { pcall(f, ...) }
        local ok = results[1]
        if not ok then
            log.error("udpGate %s error: %s", tostring(cmd), tostring(results[2]))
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
