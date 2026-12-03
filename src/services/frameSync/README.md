# frameSync

帧同步游戏的公共协议与后续公共组件目录。

- `wire.lua`：UDP 通用信封（16 字节头 + HELLO/ACK/PING/PONG/BYE）
- 该目录只放跨游戏可复用的“信封层”，不放具体玩法的帧字段
- 各游戏的 INPUT/FRAME payload 放在 `games/<gameid>/proto.lua`，互不影响
- 网关只解析信封并按 sid 转发 payload，不认识业务字段
