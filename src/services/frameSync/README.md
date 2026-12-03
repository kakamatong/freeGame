# frameSync

帧同步游戏的公共协议与后续公共组件目录。

- `proto.lua`：UDP 二进制协议编解码（16 字节头 + HELLO/ACK/INPUT/FRAME/PING/PONG/BYE）
- 该目录属于业务公共层，不放 lualib；后续帧同步游戏可 `require "frameSync.proto"` 复用
- 游戏私有 payload 放在各游戏自己的目录，不要修改通用字段语义
