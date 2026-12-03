--[[
    frameSync/proto.lua
    帧同步游戏 UDP 协议编解码（通用层）

    说明：
      - 本文件是帧同步业务的公共协议，不属于 lualib 通用库
      - 20001 以及后续帧同步游戏共用头部与基础消息
      - 各游戏可在自己的目录里扩展 payload，不要改这里的通用字段语义

    职责：
      1. 统一 udpGate 与游戏房间服的二进制包格式
      2. 提供 HELLO / HELLO_ACK / INPUT / FRAME / PING / PONG 的打包与解包

    包格式：
      头部固定 16 字节：magic(2) + ver(1) + cmd(1) + sid(8) + seq(4)
      所有整数采用大端序；不依赖 string.pack，兼容 Lua 5.1+

    实现约定：
      sid 直接使用 8 字节字符串作为会话键，避免 64 位整数在 Lua 中的精度问题。
]]

local M = {}

M.MAGIC = "TG"
M.VER = 1
M.HEADER_LEN = 16
M.ZERO_SID = string.rep("\0", 8)

M.CMD = {
    HELLO = 1,
    HELLO_ACK = 2,
    INPUT = 3,
    FRAME = 4,
    PING = 5,
    PONG = 6,
    BYE = 7,
}

-- 无符号整数打包（大端）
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
    @param msg string 原始 UDP 包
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
]]
function M.packHello(gameid, roomid, userid, token)
    token = token or ""
    return u32(gameid) .. u32(roomid) .. u32(userid) .. u16(#token) .. token
end

function M.unpackHello(payload)
    if type(payload) ~= "string" or #payload < 14 then
        return nil
    end
    local gameid = r_u32(payload, 1)
    local roomid = r_u32(payload, 5)
    local userid = r_u32(payload, 9)
    local tokenLen = r_u16(payload, 13)
    if #payload < 14 + tokenLen then
        return nil
    end
    local token = payload:sub(15, 14 + tokenLen)
    return gameid, roomid, userid, token
end

--[[
    HELLO_ACK：sid + seat + frame + heartbeat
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
    INPUT：frame + buttons + aim + flags
]]
function M.packInput(frame, buttons, aim, flags)
    return u32(frame) .. u8(buttons) .. u16(aim) .. u8(flags or 0)
end

function M.unpackInput(payload)
    if type(payload) ~= "string" or #payload < 8 then
        return nil
    end
    return r_u32(payload, 1), r_u8(payload, 5), r_u16(payload, 6), r_u8(payload, 8)
end

--[[
    FRAME：frame + count + count * (seat + buttons + aim)
    说明：entries 为数组，每项 { seat, buttons, aim }
]]
function M.packFrame(frame, entries)
    entries = entries or {}
    local body = u32(frame) .. u8(#entries)
    for _, e in ipairs(entries) do
        body = body .. u8(e.seat) .. u8(e.buttons) .. u16(e.aim)
    end
    return M.packHeader(M.CMD.FRAME, M.ZERO_SID, frame) .. body
end

function M.unpackFrame(payload)
    if type(payload) ~= "string" or #payload < 5 then
        return nil
    end
    local frame = r_u32(payload, 1)
    local count = r_u8(payload, 5)
    local entries = {}
    local pos = 6
    for _ = 1, count do
        if #payload < pos + 3 then
            return nil
        end
        entries[#entries + 1] = {
            seat = r_u8(payload, pos),
            buttons = r_u8(payload, pos + 1),
            aim = r_u16(payload, pos + 2),
        }
        pos = pos + 4
    end
    return frame, entries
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
