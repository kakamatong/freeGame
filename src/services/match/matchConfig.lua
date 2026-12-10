--[[
    matchConfig.lua
    匹配系统配置文件
    位置：services/match/ 目录下，与逻辑代码在一起
]]

local matchConfig = {}

-- 默认匹配配置
matchConfig.default = {
    mode = "fixed",      -- "fixed"(固定) | "dynamic"(动态)
    maxPlayers = 2,      -- 最大人数
    minPlayers = 2,      -- 最小人数
    rateDiff = 500,      -- 战力差阈值
    robotAfterFails = 1, -- 失败多少次后匹配机器人
    robotEnabled = true, -- 是否允许机器人补位
    confirmTime = 5,     -- 确认等待时间（秒）
}

-- 游戏匹配配置
matchConfig.games = {
    [10001] = {
        queueNum = 4,
        -- 所有队列使用默认配置
    },

    [10002] = {
        queueNum = 4,

        [1] = { -- 动态匹配（2-4人）
            mode = "dynamic",
            maxPlayers = 5,
            minPlayers = 2,
            rateDiff = 1000,
            robotAfterFails = 3,
            rule = {
                itemEnabled = 1
            }
        },

        [2] = { -- 固定2人（严格匹配）
            mode = "dynamic",
            maxPlayers = 5,
            minPlayers = 2,
            rateDiff = 300,
            rule = {
                itemEnabled = 1
            }
        },

        -- queueid=3,4 使用默认配置
    },

    [10003] = { -- 算24点（2-6人）
        queueNum = 4,

        [1] = { -- 动态匹配（2-6人）
            mode = "dynamic",
            maxPlayers = 6,
            minPlayers = 2,
            rateDiff = 500,
            robotAfterFails = 3,
        },

        [2] = { -- 动态匹配（2-4人）
            mode = "dynamic",
            maxPlayers = 4,
            minPlayers = 2,
            rateDiff = 800,
            robotAfterFails = 3,
        },

        -- queueid=3,4 使用默认配置
    },

    [20001] = { -- 坦克大战（满 4 人才开，min=max=4）
        queueNum = 4,
        robotEnabled = false, -- 真人匹配，机器人不补位

        [1] = {
            mode = "dynamic",
            maxPlayers = 4,
            minPlayers = 4,
            rateDiff = 500,
            robotAfterFails = 3,
        },

        [2] = {
            mode = "dynamic",
            maxPlayers = 4,
            minPlayers = 4,
            rateDiff = 1000,
            robotAfterFails = 5,
        },

        -- queueid=3,4 与 1/2 保持一致，避免回落到默认 2 人配置
        [3] = {
            mode = "dynamic",
            maxPlayers = 4,
            minPlayers = 4,
            rateDiff = 500,
            robotAfterFails = 3,
        },

        [4] = {
            mode = "dynamic",
            maxPlayers = 4,
            minPlayers = 4,
            rateDiff = 1000,
            robotAfterFails = 5,
        },
    },
}

-- 机器人配置
matchConfig.robot = {
    enabled = true,
    minWaitTime = 30,
    fillToMax = true, -- 动态模式下是否补满到maxPlayers
}

-- 获取配置（供match.lua和matchOnSure.lua调用）
function matchConfig.get(gameid, queueid)
    local result = {}
    for k, v in pairs(matchConfig.default) do
        result[k] = v
    end

    local gameCfg = matchConfig.games[gameid]
    if not gameCfg then
        return result
    end

    -- 游戏级开关（robotEnabled / queueNum 等）也要往下继承。
    -- 之前只合并了 queue 子表，导致 game 上的 robotEnabled = false 被丢掉，
    -- 回落到默认 true，于是排队一会儿就补机器人。
    for k, v in pairs(gameCfg) do
        if type(k) ~= "number" then
            result[k] = v
        end
    end

    local queueCfg = gameCfg[queueid]
    if queueCfg then
        for k, v in pairs(queueCfg) do
            result[k] = v
        end
    end

    return result
end

return matchConfig
