--[[
    logic.lua
    坦克大战(20001)战斗逻辑骨架

    当前阶段只保留帧推进和输入入口，不实现坦克、子弹、碰撞。
    后续按帧同步方案补齐：
      1. 定点数数学与确定性随机
      2. 坦克移动/炮塔/开火
      3. 子弹扫掠碰撞与伤害
      4. 地图状态与道具刷新
      5. 每 N 帧状态哈希
]]

local Logic = {}
Logic.__index = Logic

--[[
    创建一局逻辑世界
    @param roomid number 房间 ID
    @return table logic 实例
]]
function Logic.new(roomid)
    local obj = {
        roomid = roomid,
        frame = 0,
        seed = 0,
    }
    return setmetatable(obj, Logic)
end

--[[
    推进一帧
    @param entries table 本帧各座位输入 { { seat, buttons, aim }, ... }
]]
function Logic:step(entries)
    self.frame = self.frame + 1
    -- TODO: 在这里执行确定性世界推进
    return self.frame
end

return Logic
