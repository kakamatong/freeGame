# 坦克大战(20001) UDP 骨架

> 状态：第一阶段框架，仅打通「UDP 会话 -> 输入 -> 30Hz 帧广播」链路。
> 不包含坦克、子弹、碰撞、结算等玩法逻辑，也不影响 10001/10002/10003。

## 1. 拓扑

```
客户端
  ├─ wss  -> wsGameGate -> games/server -> 房间服（控制消息：进房/准备/结算）
  └─ udp  -> udpGate（每游戏节点一个监听端口）
                └─ 按 gameid + roomid 找到房间服，转发输入/广播帧
```

- `udpGate` 与 `games/server` 在同一 skynet 进程（同一游戏节点），避免中心网关多一跳 TCP。
- 房间在哪个节点，客户端就连哪个节点的 UDP 端口；端点通过 `games/server.getUdpEndpoint` 获取。

## 2. 新增/修改文件

新增：
- `src/services/frameSync/wire.lua`：帧同步通用信封（头、HELLO/ACK、PING/PONG）
- `src/services/games/20001/proto.lua`：20001 自己的 INPUT/FRAME payload
- `src/services/udpGate.lua`：UDP 会话网关
- `src/services/games/20001/config.lua`：20001 房间常量
- `src/services/games/20001/logic.lua`：逻辑骨架（当前只推进帧号）
- `src/services/games/20001/room.lua`：20001 房间服务
- `proto/game20001/c2s.sproto`、`proto/game20001/s2c.sproto`：占位协议

修改：
- `src/services/games/config.lua`：注册 20001
- `src/services/games/server.lua`：房间数据透传 UDP 端点；新增 `getUdpEndpoint`
- `src/services/clusterManager/server.lua`：配置了 `udpPort` 的节点启动 `udpGate`
- `config/configGame`、`config/configGame2`：增加 `udpHost/udpPort/udpPublicHost/udpPublicPort`

## 3. 包格式

固定头 16 字节，大端：

| 字段 | 长度 | 说明 |
|---|---|---|
| magic | 2 | `TG` |
| ver | 1 | 当前为 1 |
| cmd | 1 | 命令字 |
| sid | 8 | 会话 ID；HELLO 时为 0 |
| seq | 4 | 包序号 |

> 下面的 `INPUT` / `FRAME` payload 是 20001 自己的定义；其他帧同步游戏应在自己的 `games/<gameid>/proto.lua` 里定义，通用层不规定业务字段。

命令字：
- 1 `HELLO`：gameid(4) + roomid(4) + userid(4) + tokenLen(2) + token
- 2 `HELLO_ACK`：seat(1) + frame(4) + heartbeat(2)；sid 在头部
- 3 `INPUT`：frame(4) + buttons(1) + aim(2) + flags(1)
- 4 `FRAME`：frame(4) + count(1) + count*(seat(1)+buttons(1)+aim(2))
- 5 `PING`：clientTime(4)
- 6 `PONG`：原样回传 clientTime
- 7 `BYE`

## 4. 会话流程

1. 客户端通过 wss 完成登录/进房，拿到房间所在节点的 UDP 主机和端口。
2. 发 `HELLO`，`udpGate` 调房间服 `udpHello` 确认玩家在房间，返回 sid、seat、当前帧。
3. 之后每个包带 sid；网关按 sid 查表，更新 addr（支持 NAT 重绑定）。
4. `INPUT` 转发给房间服；房间服按帧缓存。
5. 房间服 30Hz 推进一帧，打包 `FRAME` 调 `udpGate.broadcast` 下发给同房所有 sid。
6. 15 秒无包：网关删会话并通知房间服 `udpTimeout`，后续可接 AI 托管。

## 5. 启动配置

`config/configGame`：

```
udpHost = "0.0.0.0"
udpPort = 9010
udpPublicHost = "minigame.qiudaoyu.xyz"
udpPublicPort = 9010
```

`config/configGame2` 用 9011。

未配置 `udpPort` 的节点不会启动 UDP 网关，现有游戏行为不变。

## 6. 已实现的边界

- 一个 UDP socket 管所有会话，不为每个玩家开协程/服务。
- sid 是会话身份，ip:port 只做路由缓存。
- 超时清扫、输入帧窗口限制。
- seq 使用 64 槽滑动窗口：乱序到达的包可接受，重复包和落后 64 个以上的包丢弃；按 2^32 取模比较，兼容客户端 seq 回绕。
- 帧广播只遍历同房 sid。

## 7. 尚未实现（后续）

- `udpToken` 的真实校验（当前 `udpHello` 只校验玩家在房间）
- 每会话/每 IP 限速与包长上限
- KCP/重传/乱序处理（当前输入靠客户端冗余，未做可靠层）
- 坦克/子弹/碰撞/结算等 20001 实际玩法
- 30Hz 精确节拍（当前 `skynet.timeout(3)` 约 33Hz）
- 客户端接入与端点下发链路
- 阿里云安全组放行 UDP 端口

## 8. 本地校验

- Lua 语法：luaparse 逐文件通过
- 协议：`frameSync.wire` + `games.20001.proto` 的 HELLO/ACK/INPUT/FRAME/PING 往返断言通过
- 服务行为：用 skynet/socket 桩模拟 HELLO、INPUT、broadcast、超时清扫、房间帧循环，全部通过
- sproto：`sproto_to_ts.py` 解析 20001 两个协议文件通过
