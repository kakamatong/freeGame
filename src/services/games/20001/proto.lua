--[[
    games/20001/proto.lua
    坦克大战(20001) 的帧数据协议

    边界：
      - 本文件只定义 20001 自己的 INPUT / FRAME payload
      - 通用头、HELLO/ACK、PING/PONG 在 frameSync/wire.lua
      - 其他帧同步游戏可以照这个文件各写各的，不需要复用这里的字段

    20001 一帧的输入：
      frame(4) + buttons(1) + aim(2) + flags(1) + x(2) + y(2) + heading(1)
    20001 一帧的广播：
      frame(4) + count(1) + count * (seat(1) + buttons(1) + aim(2) + x(2) + y(2) + heading(1))

    x/y 是 UI_BTN_TEST 在父容器里的坐标（0~65535），用于拖拽同步验证。
]]

local wire = require "frameSync.wire"

local M = {}

--[[
    INPUT：frame + buttons + aim + flags + x + y
]]
function M.packInput(frame, buttons, aim, flags, x, y, heading)
    return wire.u32(frame) .. wire.u8(buttons) .. wire.u16(aim) .. wire.u8(flags or 0)
        .. wire.u16(x or 0) .. wire.u16(y or 0) .. wire.u8(heading or 0)
end

function M.unpackInput(payload)
    if type(payload) ~= "string" or #payload < 13 then
        return nil
    end
    return wire.r_u32(payload, 1), wire.r_u8(payload, 5), wire.r_u16(payload, 6), wire.r_u8(payload, 8),
        wire.r_u16(payload, 9), wire.r_u16(payload, 11), wire.r_u8(payload, 13)
end

--[[
    FRAME：frame + count + count * (seat + buttons + aim)
    说明：entries 为数组，每项 { seat, buttons, aim }
]]
function M.packFrame(frame, entries)
    entries = entries or {}
    local body = wire.u32(frame) .. wire.u8(#entries)
    for _, e in ipairs(entries) do
        body = body .. wire.u8(e.seat) .. wire.u8(e.buttons) .. wire.u16(e.aim)
            .. wire.u16(e.x or 0) .. wire.u16(e.y or 0) .. wire.u8(e.heading or 0)
    end
    return wire.packHeader(wire.CMD.FRAME, wire.ZERO_SID, frame) .. body
end

function M.unpackFrame(payload)
    if type(payload) ~= "string" or #payload < 5 then
        return nil
    end
    local frame = wire.r_u32(payload, 1)
    local count = wire.r_u8(payload, 5)
    local entries = {}
    local pos = 6
    for _ = 1, count do
        if #payload < pos + 3 then
            return nil
        end
        entries[#entries + 1] = {
            seat = wire.r_u8(payload, pos),
            buttons = wire.r_u8(payload, pos + 1),
            aim = wire.r_u16(payload, pos + 2),
            x = wire.r_u16(payload, pos + 4),
            y = wire.r_u16(payload, pos + 6),
            heading = wire.r_u8(payload, pos + 8),
        }
        pos = pos + 9
    end
    return frame, entries
end

return M
