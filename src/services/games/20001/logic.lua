--[[
    games/20001/logic.lua
    坦克大战(20001) 服务端权威战斗逻辑

    职责：
      - 30Hz 固定步长推进坦克移动、墙体/坦克碰撞
      - 开火、子弹扫掠、回弹、命中、血量、死亡
      - 输出完整状态快照，供客户端重连/校正

    说明：
      - 客户端 CompGameMap/BulletSystem 是表现与本地预测
      - 本文件是唯一权威状态；客户端快照以此为准
      - 步长固定 0.033 秒，与客户端 STEP_INTERVAL_MS 对齐
]]

local Map = require "games.20001.map"

local M = {}
M.__index = M

local CELL = 120
local TANK_HALF_W = 22
local TANK_HALF_H = 40
local MOVE_THRESHOLD = 0.5
local SKIN = 2
local THICK_HALF = 8
local THIN_HALF = 4
local BULLET_RADIUS = 5
local MAX_BOUNCES = 3
local MAX_STEP_REFLECTIONS = 8
local WALL_EPSILON = 0.05
local DT = 0.033
local PI = math.pi

local NUDGE_DIRS = {
    { 1, 0 }, { -1, 0 }, { 0, 1 }, { 0, -1 },
    { 0.7071, 0.7071 }, { 0.7071, -0.7071 },
    { -0.7071, 0.7071 }, { -0.7071, -0.7071 },
}

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function buildSegments(map)
    local list = {}
    for r = 0, map.rows - 1 do
        for c = 0, map.cols do
            local style = Map.getV(map, c, r)
            if style ~= Map.STYLE.NONE then
                list[#list + 1] = {
                    x1 = c * CELL, y1 = r * CELL,
                    x2 = c * CELL, y2 = (r + 1) * CELL,
                    half = style == Map.STYLE.THICK and THICK_HALF or THIN_HALF,
                }
            end
        end
    end
    for r = 0, map.rows do
        for c = 0, map.cols - 1 do
            local style = Map.getH(map, c, r)
            if style ~= Map.STYLE.NONE then
                list[#list + 1] = {
                    x1 = c * CELL, y1 = r * CELL,
                    x2 = (c + 1) * CELL, y2 = r * CELL,
                    half = style == Map.STYLE.THICK and THICK_HALF or THIN_HALF,
                }
            end
        end
    end
    return list
end

local function pointSegmentDistance(px, py, x1, y1, x2, y2)
    local dx, dy = x2 - x1, y2 - y1
    local lenSq = dx * dx + dy * dy
    local t = 0
    if lenSq > 0 then
        t = ((px - x1) * dx + (py - y1) * dy) / lenSq
        t = clamp(t, 0, 1)
    end
    local cx, cy = x1 + dx * t, y1 + dy * t
    return math.sqrt((px - cx) ^ 2 + (py - cy) ^ 2)
end

local function pointRectDistance(px, py, halfU, halfV)
    local du = math.max(math.abs(px) - halfU, 0)
    local dv = math.max(math.abs(py) - halfV, 0)
    return math.sqrt(du * du + dv * dv)
end

local function segmentIntersectsRect(u1, v1, u2, v2, halfU, halfV)
    local t0, t1 = 0, 1
    local du, dv = u2 - u1, v2 - v1
    local function clip(p, q)
        if p == 0 then return q >= 0 end
        local r = q / p
        if p < 0 then
            if r > t1 then return false end
            if r > t0 then t0 = r end
        else
            if r < t0 then return false end
            if r < t1 then t1 = r end
        end
        return true
    end
    if not clip(-du, u1 + halfU) then return false end
    if not clip(du, halfU - u1) then return false end
    if not clip(-dv, v1 + halfV) then return false end
    if not clip(dv, halfV - v1) then return false end
    return true
end

local function rectSegmentDepth(x, y, heading, halfW, halfH, seg)
    local cos, sin = math.cos(heading), math.sin(heading)
    local function toLocal(px, py)
        local dx, dy = px - x, py - y
        return dx * cos + dy * sin, -dx * sin + dy * cos
    end
    local au, av = toLocal(seg.x1, seg.y1)
    local bu, bv = toLocal(seg.x2, seg.y2)

    if segmentIntersectsRect(au, av, bu, bv, halfH + seg.half, halfW + seg.half) then
        return seg.half + 6
    end

    local dist = math.min(
        pointSegmentDistance(halfH, halfW, au, av, bu, bv),
        pointSegmentDistance(halfH, -halfW, au, av, bu, bv),
        pointSegmentDistance(-halfH, halfW, au, av, bu, bv),
        pointSegmentDistance(-halfH, -halfW, au, av, bu, bv),
        pointRectDistance(au, av, halfH, halfW),
        pointRectDistance(bu, bv, halfH, halfW)
    )
    if dist < seg.half then
        return seg.half - dist
    end
    return 0
end

local function wallDepth(segments, x, y, heading, halfW, halfH)
    local effW = math.max(1, halfW - SKIN)
    local effH = math.max(1, halfH - SKIN)
    local radius = math.sqrt(halfW * halfW + halfH * halfH)
    local depth = 0
    for _, seg in ipairs(segments) do
        if not (x + radius < math.min(seg.x1, seg.x2) - seg.half or
                x - radius > math.max(seg.x1, seg.x2) + seg.half or
                y + radius < math.min(seg.y1, seg.y2) - seg.half or
                y - radius > math.max(seg.y1, seg.y2) + seg.half) then
            depth = depth + rectSegmentDepth(x, y, heading, effW, effH, seg)
        end
    end
    return depth
end

local function tankBlocked(segments, x, y, heading, halfW, halfH)
    return wallDepth(segments, x, y, heading, halfW, halfH) > 0.01
end

local function depenetrate(segments, x, y, heading, halfW, halfH)
    if not tankBlocked(segments, x, y, heading, halfW, halfH) then
        return x, y
    end
    for dist = 2, 48, 2 do
        for _, dir in ipairs(NUDGE_DIRS) do
            local nx, ny = x + dir[1] * dist, y + dir[2] * dist
            if not tankBlocked(segments, nx, ny, heading, halfW, halfH) then
                return nx, ny
            end
        end
    end
    return x, y
end

local function obbOverlap(ax, ay, ah, aHalfW, aHalfH, bx, by, bh, bHalfW, bHalfH)
    local axes = {
        { math.cos(ah), math.sin(ah) },
        { -math.sin(ah), math.cos(ah) },
        { math.cos(bh), math.sin(bh) },
        { -math.sin(bh), math.cos(bh) },
    }
    local dx, dy = bx - ax, by - ay
    for _, axis in ipairs(axes) do
        local nx, ny = axis[1], axis[2]
        local ra = math.abs(math.cos(ah) * nx + math.sin(ah) * ny) * aHalfH +
            math.abs(-math.sin(ah) * nx + math.cos(ah) * ny) * aHalfW
        local rb = math.abs(math.cos(bh) * nx + math.sin(bh) * ny) * bHalfH +
            math.abs(-math.sin(bh) * nx + math.cos(bh) * ny) * bHalfW
        if math.abs(dx * nx + dy * ny) > ra + rb then
            return false
        end
    end
    return true
end

local function moveWithCollision(segments, x, y, heading, dx, dy, halfW, halfH)
    if dx == 0 and dy == 0 then
        return x, y, false
    end
    x, y = depenetrate(segments, x, y, heading, halfW, halfH)
    local currentDepth = wallDepth(segments, x, y, heading, halfW, halfH)
    local candidates = { { x + dx, y + dy } }
    if dx ~= 0 then candidates[#candidates + 1] = { x + dx, y } end
    if dy ~= 0 then candidates[#candidates + 1] = { x, y + dy } end
    local bestX, bestY, bestDepth = x, y, currentDepth
    local improved = false
    for _, c in ipairs(candidates) do
        local depth = wallDepth(segments, c[1], c[2], heading, halfW, halfH)
        if depth <= 0.01 then
            return c[1], c[2], false
        end
        if depth < bestDepth - 1e-6 then
            bestX, bestY, bestDepth = c[1], c[2], depth
            improved = true
        end
    end
    return bestX, bestY, improved
end

local function tryRotate(segments, x, y, fromHeading, toHeading, halfW, halfH)
    x, y = depenetrate(segments, x, y, fromHeading, halfW, halfH)
    local currentDepth = wallDepth(segments, x, y, fromHeading, halfW, halfH)
    local directDepth = wallDepth(segments, x, y, toHeading, halfW, halfH)
    if directDepth <= 0.01 or directDepth <= math.min(currentDepth + 0.05, 0.6) then
        return toHeading, x, y
    end
    local bestHeading, bestX, bestY, bestDepth = fromHeading, x, y, directDepth
    for dist = 2, 8, 2 do
        for _, dir in ipairs(NUDGE_DIRS) do
            local nx, ny = x + dir[1] * dist, y + dir[2] * dist
            local depth = wallDepth(segments, nx, ny, toHeading, halfW, halfH)
            if depth <= 0.01 then
                return toHeading, nx, ny
            end
            if depth < bestDepth - 1e-6 then
                bestHeading, bestX, bestY, bestDepth = toHeading, nx, ny, depth
            end
        end
    end
    return bestHeading, bestX, bestY
end

local function findPoseClear(segments, cx, cy, heading, ox, oy, oh, halfW, halfH)
    for dist = 2, 12, 2 do
        for _, dir in ipairs(NUDGE_DIRS) do
            local nx, ny = cx + dir[1] * dist, cy + dir[2] * dist
            if not tankBlocked(segments, nx, ny, heading, halfW, halfH) and
                not obbOverlap(nx, ny, heading, halfW, halfH, ox, oy, oh, halfW, halfH) then
                return nx, ny
            end
        end
    end
    return nil
end

-- 子弹几何 ------------------------------------------------------------

local function pointInWall(segments, x, y, radius)
    for _, seg in ipairs(segments) do
        if pointSegmentDistance(x, y, seg.x1, seg.y1, seg.x2, seg.y2) <= seg.half + radius then
            return true
        end
    end
    return false
end

local function rayAabb(ox, oy, dx, dy, minX, minY, maxX, maxY, maxDist)
    local tmin, tmax = 0, maxDist
    local nx, ny = 0, 0
    if math.abs(dx) < 1e-9 then
        if ox < minX or ox > maxX then return nil end
    else
        local t1, t2 = (minX - ox) / dx, (maxX - ox) / dx
        if t1 > t2 then t1, t2 = t2, t1 end
        if t1 > tmin then tmin, nx, ny = t1, (dx > 0 and -1 or 1), 0 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end
    if math.abs(dy) < 1e-9 then
        if oy < minY or oy > maxY then return nil end
    else
        local t1, t2 = (minY - oy) / dy, (maxY - oy) / dy
        if t1 > t2 then t1, t2 = t2, t1 end
        if t1 > tmin then tmin, nx, ny = t1, 0, (dy > 0 and -1 or 1) end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end
    if tmin <= 1e-4 or (nx == 0 and ny == 0) then return nil end
    return tmin, nx, ny
end

local function raycastWalls(segments, x, y, dx, dy, maxDist, radius)
    local best
    for _, seg in ipairs(segments) do
        local half = seg.half + radius
        local minX = math.min(seg.x1, seg.x2) - half
        local maxX = math.max(seg.x1, seg.x2) + half
        local minY = math.min(seg.y1, seg.y2) - half
        local maxY = math.max(seg.y1, seg.y2) + half
        local t, nx, ny = rayAabb(x, y, dx, dy, minX, minY, maxX, maxY, maxDist)
        if t and (not best or t < best.t - 1e-6) then
            best = { t = t, x = x + dx * t, y = y + dy * t, nx = nx, ny = ny }
        end
    end
    return best
end

local function segmentHitsTank(px, py, dx, dy, maxDist, tank, radius)
    local cos, sin = math.cos(tank.heading), math.sin(tank.heading)
    local ox = (px - tank.x) * cos + (py - tank.y) * sin
    local oy = -(px - tank.x) * sin + (py - tank.y) * cos
    local ddx = dx * cos + dy * sin
    local ddy = -dx * sin + dy * cos
    local halfU, halfV = TANK_HALF_H + radius, TANK_HALF_W + radius
    local tmin, tmax = 0, maxDist
    if math.abs(ddx) < 1e-9 then
        if ox < -halfU or ox > halfU then return nil end
    else
        local t1, t2 = (-halfU - ox) / ddx, (halfU - ox) / ddx
        if t1 > t2 then t1, t2 = t2, t1 end
        if t1 > tmin then tmin = t1 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end
    if math.abs(ddy) < 1e-9 then
        if oy < -halfV or oy > halfV then return nil end
    else
        local t1, t2 = (-halfV - oy) / ddy, (halfV - oy) / ddy
        if t1 > t2 then t1, t2 = t2, t1 end
        if t1 > tmin then tmin = t1 end
        if t2 < tmax then tmax = t2 end
        if tmin > tmax then return nil end
    end
    if tmin < 0 or tmin > maxDist then return nil end
    return tmin
end

-- 构造 ----------------------------------------------------------------

function M.new(opts)
    local self = setmetatable({}, M)
    self.roomid = opts.roomid
    self.map = opts.map
    self.segments = buildSegments(opts.map)
    self.params = opts.params or {}
    self.teamFlags = opts.teamFlags or {}
    self.maxHp = opts.maxHp or 1
    self.friendlyFire = opts.friendlyFire ~= false
    self.frame = 0
    self.nextBulletId = 1
    self.bullets = {}
    self.tanks = {}
    -- 实际参与的座位（升序）；好友房可能只坐 1、3 号位，不能假设座位连续
    self.seats = {}
    -- 每座位对局统计：enemyKills = 击毁非同队坦克数，friendlyHits = 误伤同队坦克次数（含自己）
    self.stats = {}

    local spawnList = opts.spawns or {}
    local spawnBySeat = {}
    for i, spawn in ipairs(spawnList) do
        local seat = tonumber(spawn.seat) or i
        seat = math.floor(seat)
        spawnBySeat[seat] = spawn
        self.seats[#self.seats + 1] = seat
    end
    table.sort(self.seats)

    for _, seat in ipairs(self.seats) do
        local spawn = spawnBySeat[seat]
        local team = tonumber(self.teamFlags[seat]) or (seat - 1)
        team = clamp(math.floor(team), 0, 15)
        self.tanks[seat] = {
            seat = seat,
            x = (spawn.col - 0.5) * CELL,
            y = (spawn.row - 0.5) * CELL,
            heading = -PI / 2,
            moving = false,
            hp = self.maxHp,
            alive = true,
            team = team,
            fireCooldown = 0,
        }
        self.stats[seat] = {
            enemyKills = 0,
            friendlyHits = 0,
            rank = 0, -- 名次：被击毁时按当时存活数确定，存活到终局统一为 1
        }
    end
    return self
end

function M:playerCount()
    return #self.seats
end

function M:teamOf(seat)
    local tank = self.tanks[seat]
    return tank and tank.team or clamp(seat - 1, 0, 15)
end

-- 存活队伍数：按 team 去重统计还活着的队伍数量
function M:aliveTeamCount()
    local seen, count = {}, 0
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        if tank and tank.alive then
            local team = tank.team or (tank.seat - 1)
            if not seen[team] then
                seen[team] = true
                count = count + 1
            end
        end
    end
    return count
end

function M:firstOther(seat)
    for _, otherSeat in ipairs(self.seats) do
        local tank = self.tanks[otherSeat]
        if tank and tank.seat ~= seat and tank.alive then
            return tank
        end
    end
    return nil
end

function M:simulate(tank, steerAngle, throttle, gear, dt)
    if not tank.alive then
        tank.moving = false
        return
    end
    if throttle <= 0 then
        tank.moving = false
        return
    end

    local halfW, halfH = TANK_HALF_W, TANK_HALF_H
    local wallMap = self.segments
    local cx, cy = tank.x, tank.y

    local targetHeading = gear >= 0 and steerAngle or steerAngle + PI
    local diff = targetHeading - tank.heading
    while diff > PI do diff = diff - PI * 2 end
    while diff < -PI do diff = diff + PI * 2 end
    local maxTurn = (self.params.TURN_SPEED_X100 or 300) / 100 * dt
    local nextHeading = tank.heading + clamp(diff, -maxTurn, maxTurn)

    local prevHeading, prevX, prevY = tank.heading, cx, cy
    local h, nx, ny = tryRotate(wallMap, cx, cy, tank.heading, nextHeading, halfW, halfH)
    tank.heading, cx, cy = h, nx, ny

    local other = self:firstOther(tank.seat)
    if other and obbOverlap(cx, cy, tank.heading, halfW, halfH, other.x, other.y, other.heading, halfW, halfH) then
        local fx, fy = findPoseClear(wallMap, cx, cy, tank.heading, other.x, other.y, other.heading, halfW, halfH)
        if fx then
            cx, cy = fx, fy
        else
            tank.heading, cx, cy = prevHeading, prevX, prevY
        end
    end

    tank.x, tank.y = cx, cy

    local speed = 0
    if throttle > MOVE_THRESHOLD then
        speed = (self.params.MOVE_SPEED or 200) * (throttle - MOVE_THRESHOLD) / (1 - MOVE_THRESHOLD)
        if gear < 0 then speed = -speed end
    end
    tank.moving = speed ~= 0

    if tank.moving then
        local step = speed * dt
        local dx, dy = math.cos(tank.heading) * step, math.sin(tank.heading) * step
        local mx, my = moveWithCollision(wallMap, cx, cy, tank.heading, dx, dy, halfW, halfH)
        local hitsTank = other and obbOverlap(mx, my, tank.heading, halfW, halfH,
            other.x, other.y, other.heading, halfW, halfH)
        if hitsTank then
            local sx, sy = moveWithCollision(wallMap, cx, cy, tank.heading, dx, 0, halfW, halfH)
            local hitsX = other and obbOverlap(sx, sy, tank.heading, halfW, halfH,
                other.x, other.y, other.heading, halfW, halfH)
            if not hitsX then
                mx, my = sx, sy
            else
                local tx, ty = moveWithCollision(wallMap, cx, cy, tank.heading, 0, dy, halfW, halfH)
                local hitsY = other and obbOverlap(tx, ty, tank.heading, halfW, halfH,
                    other.x, other.y, other.heading, halfW, halfH)
                if not hitsY then
                    mx, my = tx, ty
                else
                    mx, my = cx, cy
                    tank.moving = false
                end
            end
        end
        tank.x, tank.y = mx, my
    end
end

function M:countBullets(seat)
    local count = 0
    for _, b in ipairs(self.bullets) do
        if b.ownerSeat == seat then count = count + 1 end
    end
    return count
end

function M:trySpawn(tank, lifeMs)
    local cos, sin = math.cos(tank.heading), math.sin(tank.heading)
    local offsets = {
        TANK_HALF_H + BULLET_RADIUS + 1,
        TANK_HALF_H + 2,
        TANK_HALF_H,
        0,
    }
    for _, offset in ipairs(offsets) do
        local x, y = tank.x + cos * offset, tank.y + sin * offset
        if not pointInWall(self.segments, x, y, BULLET_RADIUS) then
            self.bullets[#self.bullets + 1] = {
                id = self.nextBulletId,
                ownerSeat = tank.seat,
                ownerTeam = tank.team,
                x = x, y = y,
                dx = cos, dy = sin,
                bounces = 0,
                lifeMs = lifeMs,
            }
            self.nextBulletId = self.nextBulletId + 1
            return true
        end
    end
    return false
end

-- 当前存活队伍 flag 列表（升序去重）
function M:aliveTeams()
    local seen, teams = {}, {}
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        if tank and tank.alive then
            local team = tank.team or (tank.seat - 1)
            if not seen[team] then
                seen[team] = true
                teams[#teams + 1] = team
            end
        end
    end
    table.sort(teams)
    return teams
end

-- 胜利队伍 flag：只剩一支存活队伍时返回该 team，否则返回 nil
function M:getWinTeam()
    local teams = self:aliveTeams()
    if #teams == 1 then
        return teams[1]
    end
    return nil
end

-- 当前存活坦克数
function M:aliveCount()
    local count = 0
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        if tank and tank.alive then
            count = count + 1
        end
    end
    return count
end

function M:applyDamage(seat, damage)
    local tank = self.tanks[seat]
    if not tank or not tank.alive then return false, false end
    tank.hp = math.max(0, tank.hp - damage)
    local died = false
    if tank.hp <= 0 then
        tank.hp = 0
        tank.alive = false
        tank.moving = false
        died = true
        -- 名次 = 击毁后剩余存活数 + 1；例如 6 人局第一个被击毁为第 6 名
        local stats = self.stats[seat]
        if stats then
            stats.rank = self:aliveCount() + 1
        end
    end
    return true, died
end

--[[
    终局定格名次：仍存活的座位并列第 1（标准竞赛排名，下一名为存活数 + 1 之后的既有淘汰名次）
    返回是否有座位被补全名次
]]
function M:finalizeRanks()
    local changed = false
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        local stats = self.stats[seat]
        if tank and tank.alive and stats and stats.rank == 0 then
            stats.rank = 1
            changed = true
        end
    end
    return changed
end

--[[
    对局统计：按座位返回一份拷贝，避免外部直接修改内部状态
    enemyKills：击毁其他 team 坦克数量
    friendlyHits：误伤自己 team 坦克次数（包含自己）
]]
function M:getSeatStats(seat)
    local s = self.stats[seat]
    if not s then return nil end
    return {
        seat = seat,
        enemyKills = s.enemyKills,
        friendlyHits = s.friendlyHits,
        rank = s.rank or 0,
    }
end

function M:getAllStats()
    local result = {}
    for _, seat in ipairs(self.seats) do
        local s = self.stats[seat]
        result[seat] = {
            seat = seat,
            enemyKills = s and s.enemyKills or 0,
            friendlyHits = s and s.friendlyHits or 0,
            rank = s and s.rank or 0,
        }
    end
    return result
end

function M:advanceBullet(bullet, distance, hits)
    local remaining = distance
    local reflections = 0
    while remaining > 1e-6 do
        reflections = reflections + 1
        if reflections > MAX_STEP_REFLECTIONS then return false end

        local wallHit = raycastWalls(self.segments, bullet.x, bullet.y, bullet.dx, bullet.dy, remaining, BULLET_RADIUS)
        local tankDist, hitTank = nil, nil
        for _, seat in ipairs(self.seats) do
            local tank = self.tanks[seat]
            if tank and tank.alive then
                local skip = false
                if not self.friendlyFire then
                    skip = tank.seat == bullet.ownerSeat or tank.team == bullet.ownerTeam
                end
                if not skip then
                    local t = segmentHitsTank(bullet.x, bullet.y, bullet.dx, bullet.dy, remaining, tank, BULLET_RADIUS)
                    if t and (not tankDist or t < tankDist) then
                        tankDist, hitTank = t, tank
                    end
                end
            end
        end

        if tankDist and hitTank and (not wallHit or tankDist <= wallHit.t) then
            hits[#hits + 1] = {
                ownerSeat = bullet.ownerSeat,
                targetSeat = hitTank.seat,
                x = bullet.x + bullet.dx * tankDist,
                y = bullet.y + bullet.dy * tankDist,
            }
            return false
        end

        if not wallHit then
            bullet.x = bullet.x + bullet.dx * remaining
            bullet.y = bullet.y + bullet.dy * remaining
            return true
        end

        bullet.x, bullet.y = wallHit.x, wallHit.y
        remaining = remaining - wallHit.t
        bullet.bounces = bullet.bounces + 1
        if bullet.bounces > MAX_BOUNCES then return false end

        local dot = bullet.dx * wallHit.nx + bullet.dy * wallHit.ny
        if dot < 0 then
            bullet.dx = bullet.dx - 2 * dot * wallHit.nx
            bullet.dy = bullet.dy - 2 * dot * wallHit.ny
        end
        local len = math.sqrt(bullet.dx * bullet.dx + bullet.dy * bullet.dy)
        if len > 1e-9 then
            bullet.dx, bullet.dy = bullet.dx / len, bullet.dy / len
        end
        bullet.x = bullet.x + wallHit.nx * WALL_EPSILON
        bullet.y = bullet.y + wallHit.ny * WALL_EPSILON
        remaining = remaining - WALL_EPSILON
    end
    return true
end

function M:step(entries)
    self.frame = self.frame + 1
    local dt = DT
    local dtMs = dt * 1000

    local inputBySeat = {}
    for _, e in ipairs(entries or {}) do
        inputBySeat[e.seat] = e
    end

    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        tank.fireCooldown = math.max(0, tank.fireCooldown - dtMs)
    end

    -- 先移动，顺序固定按座位
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        local input = inputBySeat[seat]
        if tank and tank.alive and input then
            local angle8 = math.floor(input.aim / 256) % 256
            local ratio8 = input.aim % 256
            if ratio8 > 0 then
                local angle = angle8 / 255 * PI * 2 - PI
                local throttle = ratio8 / 255
                local gear = (math.floor(input.buttons / 2) % 2 == 1) and -1 or 1
                self:simulate(tank, angle, throttle, gear, dt)
            else
                tank.moving = false
            end
        elseif tank then
            tank.moving = false
        end
    end

    -- 再处理开火
    for _, seat in ipairs(self.seats) do
        local tank = self.tanks[seat]
        local input = inputBySeat[seat]
        if tank and tank.alive and input and input.buttons % 2 == 1 and tank.fireCooldown <= 0 then
            local maxActive = self.params.BULLET_COUNT or 5
            if self:countBullets(seat) < maxActive then
                if self:trySpawn(tank, self.params.BULLET_LIFE_MS or 3000) then
                    tank.fireCooldown = self.params.BULLET_COOLDOWN_MS or 400
                end
            end
        end
    end

    -- 子弹推进
    local hits = {}
    local stepDistance = (self.params.BULLET_SPEED or 400) * dt
    for i = #self.bullets, 1, -1 do
        local b = self.bullets[i]
        b.lifeMs = b.lifeMs - dtMs
        if b.lifeMs <= 1e-6 then
            table.remove(self.bullets, i)
        else
            if not self:advanceBullet(b, stepDistance, hits) then
                table.remove(self.bullets, i)
            end
        end
    end
    for _, hit in ipairs(hits) do
        local applied, died = self:applyDamage(hit.targetSeat, 1)
        if applied then
            local stats = self.stats[hit.ownerSeat]
            if stats then
                local ownerTeam = self:teamOf(hit.ownerSeat)
                local targetTeam = self:teamOf(hit.targetSeat)
                if ownerTeam == targetTeam then
                    -- 同队（含自己）命中计误伤
                    stats.friendlyHits = stats.friendlyHits + 1
                elseif died then
                    -- 非同队且本次伤害击毁目标才计击毁
                    stats.enemyKills = stats.enemyKills + 1
                end
            end
        end
    end

    return self:snapshot()
end

function M:snapshot()
    local tanks = {}
    for _, seat in ipairs(self.seats) do
        local t = self.tanks[seat]
        tanks[#tanks + 1] = {
            seat = t.seat,
            x = t.x, y = t.y,
            heading = t.heading,
            hp = t.hp,
            alive = t.alive,
            team = t.team,
            fireCooldown = t.fireCooldown,
        }
    end
    local bullets = {}
    for _, b in ipairs(self.bullets) do
        bullets[#bullets + 1] = {
            id = b.id,
            ownerSeat = b.ownerSeat,
            ownerTeam = b.ownerTeam,
            x = b.x, y = b.y,
            dx = b.dx, dy = b.dy,
            bounces = b.bounces,
            lifeMs = b.lifeMs,
        }
    end
    return { frame = self.frame, tanks = tanks, bullets = bullets }
end

local function q(v, scale)
    return math.floor((tonumber(v) or 0) * scale + 0.5)
end

function M:hashText()
    local parts = { "v1", tostring(self.frame) }
    for _, seat in ipairs(self.seats) do
        local t = self.tanks[seat]
        parts[#parts + 1] = string.format("%d,%d,%d,%d,%d,%d,%d;",
            t.seat, q(t.x, 100), q(t.y, 100), q(t.heading, 1000),
            t.hp, t.alive and 1 or 0, t.team)
    end
    for _, b in ipairs(self.bullets) do
        parts[#parts + 1] = string.format("%d,%d,%d,%d,%d,%d,%d,%d,%d;",
            b.id, b.ownerSeat, b.ownerTeam, q(b.x, 100), q(b.y, 100),
            q(b.dx, 10000), q(b.dy, 10000), b.bounces, q(b.lifeMs, 1))
    end
    return table.concat(parts)
end

function M:hash()
    return Map.crc16(self:hashText())
end

return M
