--[[
    games/20001/map.lua
    坦克大战(20001) 地图墙壁数据：按"墙线"存，不是每格四面

    网格（默认 12×6，格子 120px）：
      竖墙 V(c, r)  c ∈ 0..cols（cols+1 条纵向网格线），r ∈ 0..rows-1
      横墙 H(c, r)  c ∈ 0..cols-1，r ∈ 0..rows（rows+1 条横向网格线）
      12×6 → V 78 条 + H 84 条 = 162 条

    每条边 2 bit：0 无 / 1 粗 / 2 细 / 3 预留
    打包（与客户端 map/WallMap.ts 完全对齐）：
      ver(1) | cols(1) | rows(1) | flags(1) | Vbits | Hbits | crc16(2)
      位序 index = c + r * (cols+1)，字节内低位在前
]]

local M = {}

M.VER = 1
M.FLAG_BORDER = 1
M.STYLE = { NONE = 0, THICK = 1, THIN = 2 }

-- ---------------------------------------------------------------- 工具

-- Lua 5.1 兼容的按位异或（只在生成/校验时调用，量很小）
local function bxor(a, b)
    local result, bit = 0, 1
    while a > 0 or b > 0 do
        local x, y = a % 2, b % 2
        if x ~= y then
            result = result + bit
        end
        a = (a - x) / 2
        b = (b - y) / 2
        bit = bit * 2
    end
    return result
end

local function u8(n)
    return string.char(math.floor(n) % 256)
end

-- CRC-16/CCITT-FALSE，和客户端 crc16() 一致
function M.crc16(s)
    local crc = 0xffff
    for i = 1, #s do
        crc = bxor(crc, s:byte(i) * 256)
        for _ = 1, 8 do
            if crc >= 0x8000 then
                crc = bxor((crc * 2) % 65536, 0x1021)
            else
                crc = (crc * 2) % 65536
            end
        end
    end
    return crc
end

-- ---------------------------------------------------------------- 构造

--[[
    新建一张空图
]]
function M.new(cols, rows, flags)
    cols = cols or 12
    rows = rows or 6
    local map = {
        cols = cols,
        rows = rows,
        flags = flags or 0,
        v = {},   -- 1-based: r * (cols+1) + c + 1
        h = {},   -- 1-based: r * cols + c + 1
    }
    return map
end

local function vidx(map, c, r)
    return r * (map.cols + 1) + c + 1
end

local function hidx(map, c, r)
    return r * map.cols + c + 1
end

function M.getV(map, c, r)
    return map.v[vidx(map, c, r)] or 0
end

function M.setV(map, c, r, style)
    map.v[vidx(map, c, r)] = style
end

function M.getH(map, c, r)
    return map.h[hidx(map, c, r)] or 0
end

function M.setH(map, c, r, style)
    map.h[hidx(map, c, r)] = style
end

--[[
    画外圈
]]
function M.setBorder(map, style)
    style = style or M.STYLE.THICK
    for r = 0, map.rows - 1 do
        M.setV(map, 0, r, style)
        M.setV(map, map.cols, r, style)
    end
    for c = 0, map.cols - 1 do
        M.setH(map, c, 0, style)
        M.setH(map, c, map.rows, style)
    end
    map.flags = map.flags + M.FLAG_BORDER
end

-- ---------------------------------------------------------------- 打包

local function packBits(count, getter)
    local bytes = {}
    local byteIndex = 1
    local value = 0
    local shift = 0
    for i = 0, count - 1 do
        local style = getter(i) % 4
        value = value + style * (2 ^ shift)
        shift = shift + 2
        if shift >= 8 then
            bytes[byteIndex] = u8(value)
            byteIndex = byteIndex + 1
            value = 0
            shift = 0
        end
    end
    if shift > 0 then
        bytes[byteIndex] = u8(value)
    end
    return table.concat(bytes)
end

local function unpackBits(data, count)
    local values = {}
    for i = 0, count - 1 do
        local bytePos = math.floor(i / 4) + 1
        local shift = (i % 4) * 2
        local byte = data:byte(bytePos) or 0
        values[i] = math.floor(byte / (2 ^ shift)) % 4
    end
    return values
end

--[[
    打包成网络字节
]]
function M.pack(map)
    local nv = (map.cols + 1) * map.rows
    local nh = map.cols * (map.rows + 1)

    local vBytes = packBits(nv, function(i)
        local r = math.floor(i / (map.cols + 1))
        local c = i % (map.cols + 1)
        return M.getV(map, c, r)
    end)
    local hBytes = packBits(nh, function(i)
        local r = math.floor(i / map.cols)
        local c = i % map.cols
        return M.getH(map, c, r)
    end)

    local body = u8(M.VER) .. u8(map.cols) .. u8(map.rows) .. u8(map.flags) .. vBytes .. hBytes
    local crc = M.crc16(body)
    return body .. u8(math.floor(crc / 256)) .. u8(crc % 256)
end

--[[
    解包（服务端自测 / 校验用）
]]
function M.unpack(data)
    if type(data) ~= "string" or #data < 6 then
        return nil
    end
    if data:byte(1) ~= M.VER then
        return nil
    end
    local cols = data:byte(2)
    local rows = data:byte(3)
    local flags = data:byte(4)
    local nv = (cols + 1) * rows
    local nh = cols * (rows + 1)
    local vLen = math.ceil(nv * 2 / 8)
    local hLen = math.ceil(nh * 2 / 8)
    if #data ~= 4 + vLen + hLen + 2 then
        return nil
    end

    local body = data:sub(1, #data - 2)
    local crc = data:byte(#data - 1) * 256 + data:byte(#data)
    if M.crc16(body) ~= crc then
        return nil
    end

    local map = M.new(cols, rows, flags)
    local vValues = unpackBits(data:sub(5, 4 + vLen), nv)
    for i = 0, nv - 1 do
        map.v[i + 1] = vValues[i]
    end
    local hValues = unpackBits(data:sub(5 + vLen, 4 + vLen + hLen), nh)
    for i = 0, nh - 1 do
        map.h[i + 1] = hValues[i]
    end
    return map
end

-- ---------------------------------------------------------------- 测试图

--[[
    硬编码测试地图：外框粗线 + 内部全部细线
    用来验证"墙线模型 -> 两侧格子 controller"的绘制是否正确，
    等关卡编辑器/配置表就位后删掉
]]
function M.createTest()
    local map = M.new(12, 6)
    M.setBorder(map, M.STYLE.THICK)

    -- 内部全部用细线，外框保持粗线
    -- 左上竖向隔断（从顶边往下 3 格）
    for r = 0, 2 do
        M.setV(map, 4, r, M.STYLE.THIN)
    end
    -- 左下横向隔断（接到 c=4 的竖墙）
    for c = 1, 3 do
        M.setH(map, c, 3, M.STYLE.THIN)
    end
    -- 右侧竖向隔断（从 y=2 到底边）
    for r = 2, 5 do
        M.setV(map, 8, r, M.STYLE.THIN)
    end
    -- 中上横向短墙
    for c = 5, 7 do
        M.setH(map, c, 2, M.STYLE.THIN)
    end
    -- 右下角 L 形短墙
    for r = 4, 5 do
        M.setV(map, 6, r, M.STYLE.THIN)
    end
    for c = 9, 10 do
        M.setH(map, c, 4, M.STYLE.THIN)
    end

    return map
end

-- ---------------------------------------------------------------- 出生点

--[[
    随机挑出生格子（1-based 行列），尽量避开最外圈，彼此不重复
    @param count 数量（座位数）
    @param cols,rows 地图尺寸
    @param seed 随机种子（默认用时间）
    @return 数组 { {row=, col=}, ... }
]]
function M.pickSpawns(count, cols, rows, seed)
    cols = cols or 12
    rows = rows or 6
    count = count or 2
    seed = math.floor(tonumber(seed) or os.time() * 1000) % 2147483648

    local function rand()
        seed = (seed * 1103515245 + 12345) % 2147483648
        return seed / 2147483648
    end

    -- 候选：避开最外圈，留出车体空间
    local candidates = {}
    for r = 2, rows - 1 do
        for c = 2, cols - 1 do
            candidates[#candidates + 1] = { row = r, col = c }
        end
    end

    local spawns = {}
    for i = 1, math.min(count, #candidates) do
        local idx = math.floor(rand() * #candidates) + 1
        spawns[i] = candidates[idx]
        table.remove(candidates, idx)
    end
    return spawns
end

-- ---------------------------------------------------------------- 生成

--[[
    确定性地图生成：线性同余，两端都能复现
    目前只做"外框 + 随机内部墙"，后续换成迷宫/手工模板都行
]]
function M.generate(seed, cols, rows)
    cols = cols or 12
    rows = rows or 6
    seed = math.floor(tonumber(seed) or 0) % 2147483648

    local map = M.new(cols, rows)
    M.setBorder(map, M.STYLE.THICK)

    local function rand()
        seed = (seed * 1103515245 + 12345) % 2147483648
        return seed / 2147483648
    end

    -- 内部竖墙（避开外框）
    for r = 0, rows - 1 do
        for c = 1, cols - 1 do
            if rand() < 0.22 then
                M.setV(map, c, r, M.STYLE.THICK)
            end
        end
    end

    -- 内部横墙（避开外框）
    for r = 1, rows - 1 do
        for c = 0, cols - 1 do
            if rand() < 0.22 then
                M.setH(map, c, r, M.STYLE.THICK)
            end
        end
    end

    return map
end

return M
