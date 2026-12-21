--[[
    config.lua
    坦克大战(20001)房间配置（骨架版）

    说明：
      - 本文件只定义房间生命周期需要的常量，不包含具体玩法数值
      - 逻辑帧率暂定 30Hz，与客户端帧同步方案一致
]]

local config = {
    SPROTO = {
        C2S = "game20001_c2s",
        S2C = "game20001_s2c",
    },
    MAX_PLAYERS = 8,        -- 单房最大人数（与客户端箱体上限 MAX_TANKS 对齐）
    MAX_TEAMS = 16,         -- 最多 16 个队伍（team 0~15）
    LOGIC_FPS = 30,         -- 逻辑帧率
    ROOM_GAME_TIME = 600,   -- 单局保护时限(秒)
    ROOM_WAIT_READY_TIME = 15, -- 对局开始前等待所有客户端 clientReady 的最长时间(秒)
    SETTLEMENT_SCORE_PER_SEAT = 1, -- 结算时每个座位默认获得的积分（暂定 1）
    PRIVATE_ROOM_WAIT_TIMEOUT = 3600 * 2, -- 私人房等待/局间空闲超时(秒)
    -- 匹配模式周排行榜 id（新排行榜 id，写 Redis key game<id>WeekStarRank:<weekIndex>）
    WEEK_RANK_ID = 20001,
    PRIVATE_ROOM_ROUND_TIME = 600,         -- 私人房单局保护时限(秒)
    PRIVATE_BULLET_MIN = 1,                -- 私人房可配置子弹数量下限
    PRIVATE_BULLET_MAX = 10,               -- 私人房可配置子弹数量上限
    -- 匹配模式积分规则（初始 0、最低 0；低于保护线输了不扣分；高分赢少输多）
    SCORING = {
        MATCH = {
            initial_score = 0,
            min_score = 0,
            protect_score = 500,
            max_score = 2000,
            win_max = 24,
            win_min = 2,
            lose_max = 24,
            kill_bonus = 1,
        },
    },
    MAP_COLS = 12,          -- 地图列数（与客户端 CompCubeMap 12×6 对齐）
    MAP_ROWS = 6,           -- 地图行数
    -- 权威快照下发间隔（帧）：30Hz 逻辑帧下 30 = 1 秒、60 = 2 秒；3 = 10Hz
    -- 包里自带状态哈希，改这个数字即可整体降频（当前测试值 60 = 2 秒一次）
    SNAPSHOT_EVERY_FRAMES = 60,

    -- 基础玩法参数：统一由服务端下发给客户端，客户端不再写死
    GAME_PARAMS = {
        MOVE_SPEED = 160,          -- 坦克最大速度（像素/秒）
        TURN_SPEED_X100 = 300,     -- 转向角速度 ×100（300 = 3.0 弧度/秒）
        BULLET_SPEED = 400,        -- 子弹速度（像素/秒）
        BULLET_COUNT = 5,          -- 每辆坦克同时在场上限
        BULLET_COOLDOWN_MS = 400,  -- 射击冷却（毫秒）
        BULLET_LIFE_MS = 3000,     -- 子弹存活时间（毫秒）
        TANK_HP = 1,               -- 坦克最大血量（默认 1）
        FRIENDLY_FIRE = true,      -- 友方伤害（默认开启）
    },

    -- 私人房队伍模式：playerCnt 为满员人数，teamCount 为队伍数，teamSize 为每队人数上限
    PRIVATE_TEAM_MODES = {
        ["1v1"] = { playerCnt = 2, teamCount = 2, teamSize = 1, dynamicPlayerCnt = true },
        ["2v2"] = { playerCnt = 4, teamCount = 2, teamSize = 2 },
        ["3v3"] = { playerCnt = 6, teamCount = 2, teamSize = 3 },
        ["2v2v2"] = { playerCnt = 6, teamCount = 3, teamSize = 2 },
    },
    PRIVATE_PLAY_NUMS = { [3] = true, [5] = true, [7] = true, [999] = true },
    PRIVATE_1V1_PLAYER_COUNTS = { [2] = true, [3] = true, [4] = true, [6] = true },
    -- 队伍枚举：0 绿队 / 1 蓝队 / 2 黄队 / 3 红队 / 4 灰队 / 5 紫队
    TEAM = {
        GREEN = 0,
        BLUE = 1,
        YELLOW = 2,
        RED = 3,
        GRAY = 4,
        PURPLE = 5,
    },
}

-- 房间状态
config.ROOM_STATUS = {
    NONE = 0,
    WAITTING_CONNECT = 1,
    START = 2,
    END = 3,
    HALFTIME = 4,
}

-- 玩家状态
config.PLAYER_STATUS = {
    LOADING = 1,
    OFFLINE = 2,
    ONLINE = 3,
    PLAYING = 4,
    READY = 5,
    FINISHED = 6,
}

-- 日志类型
config.LOG_TYPE = {
    CREATE_ROOM = 0,
    DESTROY_ROOM = 1,
    GAME_START = 2,
    GAME_END = 3,
    GAME_RESULT = 4,
    VOTE_DISBAND_START = 5,
    VOTE_DISBAND_END = 6,
}

-- 房间结束标记
config.ROOM_END_FLAG = {
    NONE = 0,
    GAME_END = 1,
    OUT_TIME_WAITING = 2,
    OUT_TIME_PLAYING = 3,
    READY_TIMEOUT = 4, -- 等待阶段有客户端未连入/未 clientReady 超时解散
    OWNER_DISBAND = 5, -- 房主主动解散
    VOTE_DISBAND = 6, -- 投票解散通过
}

return config
