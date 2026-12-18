--[[
    games/20001/proto.lua
    坦克大战(20001) 的帧数据协议

    边界：
      - 本文件只定义 20001 自己的 INPUT / FRAME payload
      - 通用头、HELLO/ACK、PING/PONG 在 frameSync/wire.lua
      - 其他帧同步游戏可以照这个文件各写各的，不需要复用这里的字段

    20001 一帧的输入：
      frame(4) + buttons(1) + aim(2) + flags(1)

    buttons 位定义（8 位，按位或）：
      bit0  开火（主炮）        预留
      bit1  后退挡             已用
      bit2  刹车 / 原地停       预留
      bit3  道具 / 技能 A       预留
      bit4  道具 / 技能 B       预留
      bit5  请求回放 / 观战     预留
      bit6  托管 / 挂机         预留
      bit7  协议扩展标记        预留

    aim(2 字节)：
      高 8 位  摇杆角度   0~255 → -180°~180°
      低 8 位  推杆比例   0~255 → 0~1

    flags(1 字节)：暂未使用，保留
    20001 一帧的广播：
      frame(4) + count(1) + count * (seat(1) + buttons(1) + aim(2))

    说明：只同步指令，坐标/朝向由各端按同一套逻辑重放。

    x/y 是 UI_BTN_TEST 在父容器里的坐标（0~65535），用于拖拽同步验证。
]]

local wire = require "frameSync.wire"
local Map = require "games.20001.map"

local M = {}

--[[
    INPUT：frame + buttons + aim + flags + x + y
]]
function M.packInput(frame, buttons, aim, flags)
    return wire.u32(frame) .. wire.u8(buttons) .. wire.u16(aim) .. wire.u8(flags or 0)
end

function M.unpackInput(payload)
    if type(payload) ~= "string" or #payload < 8 then
        return nil
    end
    return wire.r_u32(payload, 1), wire.r_u8(payload, 5), wire.r_u16(payload, 6), wire.r_u8(payload, 8)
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
        }
        pos = pos + 4
    end
    return frame, entries
end

--[[
    MAP：地图下发（房间开始时广播一次，之后定时重播兜底重连）
    payload 就是 map.lua 的打包结果，网关不看内容
]]
function M.packMap(map)
    return wire.packHeader(wire.CMD.MAP, wire.ZERO_SID, 0) .. Map.pack(map)
end

--[[
    SPAWN：出生点下发（每个座位一个格子，1-based 行列）
    ver 2 payload = ver(1)+2 + count(1) + count * (seat(1) + row(1) + col(1))
    显式带座位号，支持好友房非连续座位（例如只坐 1、3 号位）
]]
function M.packSpawn(spawns)
    local body = wire.u8(2) .. wire.u8(#spawns)
    for _, s in ipairs(spawns) do
        body = body .. wire.u8(s.seat or 0) .. wire.u8(s.row) .. wire.u8(s.col)
    end
    return wire.packHeader(wire.CMD.SPAWN, wire.ZERO_SID, 0) .. body
end

--[[
    GAME_CONFIG：基础玩法参数
    payload = ver(4) + moveSpeed(u16) + turnSpeedX100(u16) + bulletSpeed(u16)
              + bulletCount(u8) + bulletCooldownMs(u16) + bulletLifeMs(u16)
              + tankHp(u8) + teamCount(u8) + teamCount * team(u8) + friendlyFire(u8)
              = 15 + N 字节
    team 取低 4 位（0~15，最多 16 队）；teamCount 是座位数
    friendlyFire：1 开启（默认），0 关闭；关闭时子弹穿过自己和同队坦克
    后续加参数时升 ver，客户端按 ver 兼容（ver 1 无 tankHp/队伍/友伤）
]]
function M.packGameConfig(params, teamFlags)
    teamFlags = teamFlags or {}
    -- teamFlags 按真实座位号索引；取最大座位号展开，空座位填 seat-1 兜底
    local maxSeat = 0
    for seat in pairs(teamFlags) do
        local n = tonumber(seat)
        if n and n > maxSeat then maxSeat = n end
    end
    local teamCount = math.min(maxSeat, 16)
    local friendlyFire = params.FRIENDLY_FIRE
    if friendlyFire == nil then
        friendlyFire = true
    end
    local body = wire.u8(4)
        .. wire.u16(params.MOVE_SPEED)
        .. wire.u16(params.TURN_SPEED_X100)
        .. wire.u16(params.BULLET_SPEED)
        .. wire.u8(params.BULLET_COUNT)
        .. wire.u16(params.BULLET_COOLDOWN_MS)
        .. wire.u16(params.BULLET_LIFE_MS)
        .. wire.u8(params.TANK_HP or 1)
        .. wire.u8(teamCount)
    for seat = 1, teamCount do
        local team = math.max(0, math.min(15, math.floor(tonumber(teamFlags[seat]) or (seat - 1))))
        body = body .. wire.u8(team)
    end
    body = body .. wire.u8(friendlyFire and 1 or 0)
    return wire.packHeader(wire.CMD.GAME_CONFIG, wire.ZERO_SID, 0) .. body
end

--[[
    SNAPSHOT / STATE_HASH（服务端权威状态）
    快照字段：
      frame(u32) + tankCount(u8) + tanks + bulletCount(u8) + bullets
      tank: seat(u8) x(i32/100) y(i32/100) heading(i16/1000) hp(u8) alive(u8) team(u8) cooldown(u16)
      bullet: id(u16) ownerSeat(u8) ownerTeam(u8) x(i32/100) y(i32/100)
              dx(i16/10000) dy(i16/10000) bounces(u8) lifeMs(u16)
]]

local function i32(n)
    -- 四舍五入，必须与 Logic:hash 的 q() 和客户端 Math.round 一致
    n = math.floor((tonumber(n) or 0) + 0.5)
    if n < 0 then n = n + 4294967296 end
    return wire.u32(n)
end

local function i16(n)
    n = math.floor((tonumber(n) or 0) + 0.5)
    if n < 0 then n = n + 65536 end
    return wire.u16(n)
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- 打包快照 payload，返回 payload 和完整包
function M.packSnapshot(snapshot, stateHash)
    local tanks = snapshot.tanks or {}
    local bullets = snapshot.bullets or {}
    local body = wire.u32(snapshot.frame or 0) .. wire.u8(#tanks)
    for _, t in ipairs(tanks) do
        body = body
            .. wire.u8(clamp(t.seat, 0, 255))
            .. i32((t.x or 0) * 100)
            .. i32((t.y or 0) * 100)
            .. i16((t.heading or 0) * 1000)
            .. wire.u8(clamp(t.hp or 0, 0, 255))
            .. wire.u8(t.alive and 1 or 0)
            .. wire.u8(clamp(t.team or 0, 0, 15))
            .. wire.u16(clamp(t.fireCooldown or 0, 0, 65535))
    end
    body = body .. wire.u8(clamp(#bullets, 0, 255))
    for _, b in ipairs(bullets) do
        body = body
            .. wire.u16(clamp(b.id or 0, 0, 65535))
            .. wire.u8(clamp(b.ownerSeat or 0, 0, 255))
            .. wire.u8(clamp(b.ownerTeam or 0, 0, 15))
            .. i32((b.x or 0) * 100)
            .. i32((b.y or 0) * 100)
            .. i16((b.dx or 0) * 10000)
            .. i16((b.dy or 0) * 10000)
            .. wire.u8(clamp(b.bounces or 0, 0, 255))
            .. wire.u16(clamp(b.lifeMs or 0, 0, 65535))
    end
    -- 快照自带状态哈希，客户端应用后立即校验
    body = body .. wire.u16(stateHash or 0)
    local packet = wire.packHeader(wire.CMD.SNAPSHOT, wire.ZERO_SID, snapshot.frame or 0) .. body
    return packet, body
end

function M.packStateHash(frame, hash)
    return wire.packHeader(wire.CMD.STATE_HASH, wire.ZERO_SID, frame or 0)
        .. wire.u32(frame or 0)
        .. wire.u16(hash or 0)
end

--[[
    GAME_START：等待阶段结束、正式开局
    payload = startFrame(u32)，客户端收到后才开始输入采样与本地逻辑
]]
function M.packGameStart(startFrame)
    return wire.packHeader(wire.CMD.GAME_START, wire.ZERO_SID, startFrame or 0)
        .. wire.u32(startFrame or 0)
end

return M
