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
    MAX_PLAYERS = 10,       -- 单房最大人数
    LOGIC_FPS = 30,         -- 逻辑帧率
    ROOM_GAME_TIME = 600,   -- 单局保护时限(秒)
    MAP_COLS = 12,          -- 地图列数（与客户端 CompCubeMap 12×6 对齐）
    MAP_ROWS = 6,           -- 地图行数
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
}

-- 房间结束标记
config.ROOM_END_FLAG = {
    NONE = 0,
    GAME_END = 1,
    OUT_TIME_WAITING = 2,
    OUT_TIME_PLAYING = 3,
}

return config
