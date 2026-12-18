--[[
    frameSync/wire.lua
    帧同步 UDP 通用信封

    边界：
      - 只负责“信封”层：固定头、HELLO/ACK、PING/PONG、BYE、sid 会话
      - 不定义某一帧的业务字段（seat/buttons/aim 等由各游戏自己的 proto.lua 决定）
      - 网关只解析信封并按 sid 转发 payload，不认识具体游戏数据

    包格式：
      头部固定 16 字节：magic(2) + ver(1) + cmd(1) + sid(8) + seq(4)
      所有整数采用大端序；不依赖 string.pack，兼容 Lua 5.1+
]]

local M = {}

M.MAGIC = "TG"
M.VER = 1
M.HEADER_LEN = 16
M.ZERO_SID = string.rep("\0", 8)

-- 通用消息类型；INPUT/FRAME 的 payload 由各游戏自定义
M.CMD = {
    HELLO = 1,
    HELLO_ACK = 2,
    INPUT = 3,
    FRAME = 4,
    PING = 5,
    PONG = 6,
    BYE = 7,
    MAP = 8,   -- 地图下发（payload 由各游戏自定义，网关只按房间广播）
    SPAWN = 9, -- 出生点下发（同上，payload 由游戏自定义）
    GAME_CONFIG = 10, -- 基础玩法参数下发（速度/子弹等）
    SNAPSHOT = 11,    -- 服务端权威状态快照
    STATE_HASH = 12,  -- 状态哈希（一致性校验）
    SNAPSHOT_REQ = 13, -- 客户端请求立即补发最新快照
    GAME_START = 14,   -- 等待阶段结束、正式开局通知
}

-- 无符号整数打包（大端），游戏侧可直接复用
local function u8(n)
    n = math.floor(tonumber(n) or 0) % 256
    return string.char(n)
end

local function u16(n)
    n = math.floor(tonumber(n) or 0) % 65536
    return string.char(math.floor(n / 256) % 256, n % 256)
end

local function u32(n)
    n = math.floor(tonumber(n) or 0) % 4294967296
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256
    )
end

local function r_u8(s, pos)
    return s:byte(pos) or 0
end

local function r_u16(s, pos)
    local a, b = s:byte(pos, pos + 1)
    return (a or 0) * 256 + (b or 0)
end

local function r_u32(s, pos)
    local a, b, c, d = s:byte(pos, pos + 3)
    return (((a or 0) * 256 + (b or 0)) * 256 + (c or 0)) * 256 + (d or 0)
end

-- 64 位无符号（拆两个 u32，Lua 5.4 整数运算不丢精度）
local function u64(n)
    -- 用整除/取模保持整数精度（房间号可能超过 2^53）
    n = math.tointeger and math.tointeger(n) or math.floor(tonumber(n) or 0)
    if not n then n = 0 end
    local hi = n // 4294967296
    local lo = n % 4294967296
    return u32(hi) .. u32(lo)
end

local function r_u64(s, pos)
    local hi = r_u32(s, pos)
    local lo = r_u32(s, pos + 4)
    return hi * 4294967296 + lo
end

M.u8, M.u16, M.u32, M.u64 = u8, u16, u32, u64
M.r_u8, M.r_u16, M.r_u32, M.r_u64 = r_u8, r_u16, r_u32, r_u64

--[[
    打包固定头部
    @param cmd number 命令字
    @param sid string 8 字节会话 ID
    @param seq number 包序号
    @return string 16 字节头部
]]
function M.packHeader(cmd, sid, seq)
    assert(type(sid) == "string" and #sid == 8, "sid must be 8 bytes")
    return M.MAGIC .. string.char(M.VER, cmd) .. sid .. u32(seq)
end

--[[
    解析固定头部
    @return number|nil cmd
    @return string|nil sid
    @return number|nil seq
    @return string|nil payload
]]
function M.unpackHeader(msg)
    if type(msg) ~= "string" or #msg < M.HEADER_LEN then
        return nil
    end
    if msg:sub(1, 2) ~= M.MAGIC then
        return nil
    end
    if msg:byte(3) ~= M.VER then
        return nil
    end
    local cmd = msg:byte(4)
    local sid = msg:sub(5, 12)
    local seq = r_u32(msg, 13)
    return cmd, sid, seq, msg:sub(M.HEADER_LEN + 1)
end

--[[
    HELLO：gameid + roomid + userid + token
    这部分是会话建立所需的通用信息，与具体玩法无关
]]
function M.packHello(gameid, roomid, userid, token)
    token = token or ""
    return u32(gameid) .. u64(roomid) .. u32(userid) .. u16(#token) .. token
end

function M.unpackHello(payload)
    if type(payload) ~= "string" or #payload < 18 then
        return nil
    end
    local gameid = r_u32(payload, 1)
    local roomid = r_u64(payload, 5)   -- 房间号是 64 位，u32 会截断
    local userid = r_u32(payload, 13)
    local tokenLen = r_u16(payload, 17)
    if #payload < 18 + tokenLen then
        return nil
    end
    local token = payload:sub(19, 18 + tokenLen)
    return gameid, roomid, userid, token
end

--[[
    HELLO_ACK：seat + frame + heartbeat；sid 在头部
]]
function M.packHelloAck(sid, seat, frame, heartbeat)
    return M.packHeader(M.CMD.HELLO_ACK, sid, 0)
        .. u8(seat)
        .. u32(frame)
        .. u16(heartbeat)
end

function M.unpackHelloAck(payload)
    if type(payload) ~= "string" or #payload < 7 then
        return nil
    end
    return r_u8(payload, 1), r_u32(payload, 2), r_u16(payload, 6)
end

--[[
    PING/PONG：客户端时间戳，服务端原样回传
]]
function M.packPing(clientTime)
    return u32(clientTime)
end

function M.unpackPing(payload)
    if type(payload) ~= "string" or #payload < 4 then
        return nil
    end
    return r_u32(payload, 1)
end

return M
