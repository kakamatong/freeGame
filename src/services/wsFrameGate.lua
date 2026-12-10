--[[
    wsFrameGate.lua
    坦克大战 WebSocket 帧同步网关（Web 端兜底）

    职责：
      1. 在游戏节点上监听一个 WebSocket 端口，承载浏览器端的帧同步流量
      2. 与 udpGate 共用同一套 16 字节二进制信封（frameSync.wire）
      3. HELLO 时向房间服确认玩家身份，之后按 sid 转发输入
      4. 提供 broadcast 接口，供房间服向同房所有 WS 会话下发帧

    设计约束：
      - 不跑游戏逻辑，不做帧推进，只做会话、鉴权入口、转发
      - 浏览器不支持原生 UDP，走 TCP（WebSocket）保证协议层与 UDP 完全一致
      - 控制消息仍走现有 wss，帧网关只承载战斗输入与帧广播
      - 会话超时 15 秒，超时通知房间服做托管
]]

local skynet = require "skynet"
require "skynet.manager"
local websocket = require "http.websocket"
local wsGateserver = require "wsGateserver"
local log = require "log"
local proto = require "frameSync.wire"

local CMD = {}

local running = false
local peers = {}       -- sid -> peer
local fdSid = {}       -- fd  -> sid（一条连接同一时刻只承载一个会话）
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
    发送一个 WS 二进制包
    @param fd number 连接句柄
    @param packet string 完整二进制包
]]
local function send(fd, packet)
    if not running or not fd then
        return
    end
    local ok, err = pcall(websocket.write, fd, packet, "binary")
    if not ok then
        log.error("wsFrameGate send error: %s", tostring(err))
    end
end

--[[
    移除会话
    @param sid string 会话 ID
    @param notify boolean 是否通知房间服（超时/主动退出为 true，重连替换为 false）
    @param closeFd boolean 是否顺带关闭连接
]]
local function removePeer(sid, notify, closeFd)
    local p = peers[sid]
    if not p then
        return
    end
    peers[sid] = nil

    if fdSid[p.fd] == sid then
        fdSid[p.fd] = nil
    end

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

    if closeFd and p.fd then
        pcall(websocket.close, p.fd)
    end

    log.info("wsFrameGate remove sid=%s userid=%s roomid=%s notify=%s",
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
        log.error("wsFrameGate getGame error: %s", tostring(room))
        return nil
    end
    return room
end

--[[
    处理 HELLO：校验玩家是否在房间里，创建会话
]]
local function onHello(fd, payload)
    local gameid, roomid, userid, token = proto.unpackHello(payload)
    if not gameid or not roomid or not userid then
        log.warn("wsFrameGate bad hello fd=%s", tostring(fd))
        return
    end

    local room = findRoom(gameid, roomid)
    if not room then
        log.warn("wsFrameGate hello room not found gameid=%s roomid=%s", tostring(gameid), tostring(roomid))
        return
    end

    local ok, accepted, seat, frame = pcall(skynet.call, room, "lua", "udpHello", userid, token)
    if not ok or not accepted then
        log.warn("wsFrameGate hello rejected userid=%s roomid=%s err=%s",
            tostring(userid), tostring(roomid), tostring(accepted))
        return
    end

    -- 同一玩家重复 HELLO：旧会话直接替换，不触发房间超时
    local oldSid = userSid[userid]
    if oldSid then
        local old = peers[oldSid]
        local sameFd = old and old.fd == fd
        removePeer(oldSid, false, not sameFd)
    end

    local sid = newSid()
    peers[sid] = {
        sid = sid,
        fd = fd,
        userid = userid,
        gameid = gameid,
        roomid = roomid,
        room = room,
        seat = seat or 0,
        last = now(),
        seqHighest = nil,  -- 已收到的最大 seq
        seqWindow = {},    -- seq % SEQ_WINDOW -> seq，64 槽滑动窗口
    }
    fdSid[fd] = sid
    userSid[userid] = sid
    rooms[roomid] = rooms[roomid] or {}
    rooms[roomid][sid] = true

    send(fd, proto.packHelloAck(sid, seat or 0, frame or 0, 1000))

    -- 会话已登记，向房间要初始化数据（地图、出生点等）并单发给该客户端
    local okInit, initPackets = pcall(skynet.call, room, "lua", "getInitPackets")
    if okInit and type(initPackets) == "table" then
        for _, packet in ipairs(initPackets) do
            if packet then
                send(fd, packet)
            end
        end
    end

    log.info("wsFrameGate hello ok sid=%s fd=%s userid=%s gameid=%s roomid=%s seat=%s",
        tostring(sid), tostring(fd), tostring(userid), tostring(gameid), tostring(roomid), tostring(seat))
end

--[[
    64 槽滑动窗口去重
    规则：
      - 比 seqHighest 新：直接接受，并推进窗口
      - 比 seqHighest 旧：只有落在最近 64 个序号内、且槽里不是同一个 seq 才接受
      - 重复、过老（落后 >= 64）一律丢弃
    说明：
      - TCP 本身按序，但客户端重连/重发仍可能重复，保留这套去重与 UDP 逻辑一致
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
        p.seqHighest = seq
        w[seq % SEQ_WINDOW] = seq
        return true
    end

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
    WS 包入口
    @param fd number 连接句柄
    @param msg string 原始包（二进制帧）
]]
local function onPacket(fd, msg)
    local cmd, sid, seq, payload = proto.unpackHeader(msg)
    if not cmd then
        return
    end

    if cmd == proto.CMD.HELLO then
        onHello(fd, payload)
        return
    end

    -- 非 HELLO 一律以连接绑定的 sid 为准，防止伪造他人的 sid
    local connSid = fdSid[fd]
    if not connSid or connSid ~= sid then
        return
    end

    local p = peers[connSid]
    if not p then
        return
    end
    if not acceptSeq(p, seq) then
        return
    end

    p.last = now()

    if cmd == proto.CMD.INPUT then
        skynet.send(p.room, "lua", "udpInput", connSid, p.userid, p.seat, payload)
    elseif cmd == proto.CMD.PING then
        send(fd, proto.packHeader(proto.CMD.PONG, connSid, seq) .. (payload or ""))
    elseif cmd == proto.CMD.BYE then
        removePeer(connSid, true, true)
    elseif cmd == proto.CMD.SNAPSHOT_REQ then
        local ok, packet = pcall(skynet.call, p.room, "lua", "getLatestSnapshotPacket")
        if ok and packet then
            send(fd, packet)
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
    local timeout = {}
    for sid, p in pairs(peers) do
        if t - p.last > SESSION_TIMEOUT then
            timeout[#timeout + 1] = sid
        end
    end
    for _, sid in ipairs(timeout) do
        removePeer(sid, true, true)
    end
    skynet.timeout(100, sweep)
end

-- 网关处理器
local handler = {}

--[[
网关打开回调
]]
function handler.open(source, conf)
    running = true
    log.info("wsFrameGate open port=%s", tostring(conf and conf.port))
    skynet.timeout(100, sweep)
    return conf.address or "0.0.0.0", conf.port
end

--[[
连接建立回调
]]
function handler.connect(fd)
    log.info("wsFrameGate connect: fd=%s", tostring(fd))
end

--[[
握手回调：会话身份在 HELLO 里带，这里不做额外校验
]]
function handler.handshake(fd, header, url)
    log.info("wsFrameGate handshake fd=%s url=%s", tostring(fd), tostring(url))
end

--[[
鉴权回调：骨架阶段直接放行，真正的玩家校验在 HELLO -> room:udpHello
]]
function handler.auth(fd, header, url)
    return true, 0
end

--[[
消息回调：交给帧同步包解析
]]
function handler.message(fd, msg, msgType)
    onPacket(fd, msg)
end

--[[
连接关闭回调
]]
function handler.close(fd)
    local sid = fdSid[fd]
    if sid then
        removePeer(sid, true, false)
    end
    log.info("wsFrameGate close: fd=%s", tostring(fd))
end

--[[
错误回调
]]
function handler.error(fd, msg)
    log.info("wsFrameGate error: fd=%s msg=%s", tostring(fd), tostring(msg))
    local sid = fdSid[fd]
    if sid then
        removePeer(sid, true, false)
    end
end

--[[
Ping：刷新活跃时间
]]
function handler.ping(fd)
    local sid = fdSid[fd]
    if sid and peers[sid] then
        peers[sid].last = now()
    end
end

--[[
Pong：刷新活跃时间
]]
function handler.pong(fd)
    local sid = fdSid[fd]
    if sid and peers[sid] then
        peers[sid].last = now()
    end
end

--[[
    广播帧给同房所有 WS 会话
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
            send(p.fd, packet)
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
        removePeer(sid, false, true)
    end
    rooms[roomid] = nil
end

--[[
    调试/监控：返回当前会话与房间数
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

--[[
    自定义命令入口：wsGateserver 把未识别的 lua 命令转到这里
]]
function handler.command(cmd, source, ...)
    local f = CMD[cmd]
    if not f then
        log.warn("wsFrameGate unknown cmd: %s", tostring(cmd))
        return nil
    end
    local results = { pcall(f, ...) }
    if not results[1] then
        log.error("wsFrameGate %s error: %s", tostring(cmd), tostring(results[2]))
        return nil
    end
    local unpackFn = table.unpack or unpack
    local packed = { unpackFn(results, 2) }
    return packed[1]
end

-- 启动 WebSocket 帧同步网关
wsGateserver.start(handler, ".wsFrameGate")
