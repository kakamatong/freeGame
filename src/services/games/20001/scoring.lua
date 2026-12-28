--[[
    scoring.lua
    坦克大战(20001)匹配模式计分

    规则：
      - 初始 0 分，最低 0 分（不允许负分）
      - 低于保护线：赢加分多、输不扣分
      - 分数越高：赢加分越少、输扣分越多
      - 多人失败按名次比例扣分（名次越靠后扣得越多）
      - 击杀额外 +1 分/辆，击杀分不受本算法影响，最后直接叠加
      - 平局（winTeam == -1）整体不加不减
]]

local Scoring = {}
Scoring.__index = Scoring

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function round(n)
    return math.floor(n + 0.5)
end

function Scoring.new(config)
    config = config or {}
    local self = setmetatable({}, Scoring)
    self.initial_score = config.initial_score or 0
    self.min_score = config.min_score or 0
    self.protect_score = config.protect_score or 500
    self.max_score = config.max_score or 2000
    self.win_max = config.win_max or 24
    self.win_min = config.win_min or 2
    self.lose_max = config.lose_max or 24
    self.kill_bonus = config.kill_bonus or 1
    return self
end

--[[
    计算匹配房每座位分数变化
    @param playerScores table { [seat] = currentScore }
    @param result table battleResult（含 winTeam / teams / seats.rank / seats.enemyKills）
    @return table { [seat] = { oldScore, newScore, delta, baseDelta, killBonus } }
]]
function Scoring:calculateMatchScore(playerScores, result)
    local results = {}
    local winTeam = result and result.winTeam
    local draw = (winTeam == nil or winTeam == -1)

    local playerCount = 0
    for _, group in ipairs(result and result.teams or {}) do
        playerCount = playerCount + #(group.seats or {})
    end

    for _, group in ipairs(result and result.teams or {}) do
        for _, seatData in ipairs(group.seats or {}) do
            local seat = seatData.seat
            local oldScore = math.max(self.min_score, math.floor(tonumber(playerScores[seat]) or self.initial_score))
            local baseDelta = 0
            local killBonus = 0

            if draw then
                -- 平局不加不减
                baseDelta = 0
                killBonus = 0
            else
                local span = math.max(1, self.max_score - self.protect_score)
                local x = clamp((oldScore - self.protect_score) / span, 0, 1)
                if group.team == winTeam then
                    baseDelta = round(self.win_min + (self.win_max - self.win_min) * (1 - x))
                else
                    local rank = tonumber(seatData.rank) or 0
                    local factor = 1
                    if playerCount > 1 and rank >= 1 then
                        factor = clamp((rank - 1) / (playerCount - 1), 0, 1)
                    end
                    baseDelta = -round(self.lose_max * x * factor)
                end
                killBonus = (tonumber(seatData.enemyKills) or 0) * self.kill_bonus
            end

            local newScore = math.max(self.min_score, oldScore + baseDelta + killBonus)
            local delta = newScore - oldScore
            results[seat] = {
                oldScore = oldScore,
                newScore = newScore,
                delta = delta,
                baseDelta = baseDelta,
                killBonus = killBonus,
                rank = seatData.rank or 0,
            }
        end
    end

    return results
end

--[[
    计算好友房每座位分数变化
    规则：
      - 胜方：赢分 = 本局总人数，击毁奖励分 = 本局击毁敌方坦克数量
      - 负方：只有击毁奖励分
      - 平局：无赢分，只有击毁奖励分
    @param playerScores table { [seat] = currentScore }
    @param result table battleResult（含 winTeam / teams / seats.enemyKills）
    @return table { [seat] = { oldScore, newScore, delta, baseDelta, killBonus } }
]]
function Scoring:calculateFriendScore(playerScores, result)
    local results = {}
    local winTeam = result and result.winTeam
    local draw = (winTeam == nil or winTeam == -1)
    local totalPlayers = 0
    for _, group in ipairs(result and result.teams or {}) do
        totalPlayers = totalPlayers + #(group.seats or {})
    end

    for _, group in ipairs(result and result.teams or {}) do
        for _, seatData in ipairs(group.seats or {}) do
            local seat = seatData.seat
            local oldScore = math.max(self.min_score, math.floor(tonumber(playerScores[seat]) or self.initial_score))
            local winBonus = 0
            if not draw and group.team == winTeam then
                winBonus = totalPlayers
            end
            local killBonus = math.floor(tonumber(seatData.enemyKills) or 0) * self.kill_bonus
            local delta = winBonus + killBonus
            local newScore = oldScore + delta
            results[seat] = {
                oldScore = oldScore,
                newScore = newScore,
                delta = delta,
                baseDelta = winBonus,
                killBonus = killBonus,
                rank = seatData.rank or 0,
            }
        end
    end
    return results
end

return Scoring
