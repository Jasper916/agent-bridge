# agent-bridge

**给云端 Agent 的本地电脑受控接入方案**：云端智能体经 Tailscale 私人网络 + SSH 密钥 + 受控工具层，远程操作本地 Windows 电脑的命令行——最小权限，而不是全盘放行。

版本 **v0.3.0**（仓库版本；工具层内部版本 2.1.0，见下方对应关系）。作者：Jasper（网络安全边界安全运营）。这套方案来自真实日常使用：云端 Agent 需要远程跑本地脚本、传文件、查状态，但把整台电脑的 shell 敞开给任何 AI 工具都不对劲。于是有了这层「受控工具」。

## 定位：适用与不适用

**适用**：Agent 跑在云端、活在本地的场景——云端 Agent 远程派活、手机/聊天工具指挥电脑干活、云端 Agent 调本地工具链。

**不适用**：本地 Agent（WorkBuddy、Codex、豆包桌面版、反重力等）本身就跑在你的电脑上，直接有本地命令行权限，不需要这套，套上纯属多余。

**通用可借鉴部分**：工具层的边界设计——目录白名单、写/删确认门、审计日志。本地 Agent 权限往往过大（直接全盘 shell），这套边界对它们同样有价值，可单独取用。

**复现门槛（如实说明）**：云端侧需要能接入 Tailscale 私人网络。作者环境中这是 Muse 平台能力；换其他云端 Agent，需自行适配接入层（让它能进你的 tailnet 并发起 SSH）。工具层与安全模型与平台无关，可直接复用。

## 问题

- 云端 Agent 每次现拼 PowerShell 命令，输出靠肉眼读文本，出错率高、往返多
- 文件传输一把梭，慢链路一断整包重来
- 权限是全盘的，靠口头规矩约束；干了什么没有统一记录
- 常见的「把电脑变成 MCP 工具菜单」方案功能全，但权限面太宽、还要信任一条带密钥的公网链接

## 架构

```mermaid
flowchart LR
    A["云端 Agent"] -->|"Tailscale 私人网络<br/>ACL 只开 TCP 22"| B["本地 Windows<br/>sshd 仅密钥登录"]
    B --> C["受控工具层（本仓库）<br/>status / search / recv / send / fileops / uitree / shot<br/>JSON 进出 · 无常驻 · 无监听端口"]
    C --> D["白名单目录<br/>读/写分开配置"]
    A -.->|"可选：自建 DERP 中继<br/>治链路绕远"| B
```

- **连接层**：Tailscale 组网 + SSH 密钥登录；ACL 把 Agent 设备锁死在本地电脑的 22 端口；吊销只需删密钥
- **工具层**：一组 PowerShell 脚本 + 一个 Python 传输端，固定工具、结构化 JSON、自带自测与版本号，执行完即退出
- **中继层（可选）**：链路绕远时可在自己的云服务器自建 DERP 中继（官方 derper + `--verify-clients`），只服务自己的设备。部署见姊妹仓库 [agent-magic-guide](https://github.com/Jasper916/agent-magic-guide) 的 DERP 章节——那边是网络层（自建节点与中继），本仓库是 Agent 基础设施层（手脚与权限边界）

## 安全模型

| 防线 | 做法 |
|---|---|
| 网络 | 私人组网，不暴露公网端口；ACL 最小化（仅 SSH 22） |
| 身份 | SSH 专用密钥，密码登录关闭，新设备手动审批；吊销删密钥即可 |
| 路径 | 目录白名单：读、写分开配置，白名单外结构化拒绝；路径先规范化，`..` 穿越逃不出去 |
| 写操作 | 两步确认门：先 Plan 返回计划 + 一次性令牌，带令牌才执行；令牌绑定动作与目标、限时（默认 600 秒）、单次使用不可重放 |
| 审计 | 每次调用一行 JSON 日志（时间/工具/参数摘要/结果，含被拒记录），轮转封顶，不记文件内容与凭据 |
| 传输完整性 | 128KB 分块、每块 SHA256、断点续传只补坏块/缺块、整文件哈希终验 |

明确不做：不暴露公网链接、不给第三方 AI 开 shell/桌面控制、不装常驻服务、不开新监听端口。

## 工具清单

- `tools/status.ps1` — CPU/内存/磁盘/进程/监听端口/关键服务状态，JSON
- `tools/search.ps1 -Root <目录> -Pattern <通配> [-Text <内容>] [-Max <条数>]` — 白名单内文件搜索
- `tools/recv.ps1` / `tools/send.ps1` — 分块续传收发端（`-Mode Query/Finalize`、`-Mode Split/Cleanup`）
- `tools/fileops.ps1 -Mode PlanDelete/Delete -Path <文件> [-ConfirmToken <令牌>]` — 受确认门保护的删除（目录删除直接拒绝）
- `tools/uitree.ps1` — UI Automation 控件树只读 JSON（类型/名称/矩形，深度与节点数封顶），替代多数截图做验收
- `tools/shot.ps1` — 按需截图到白名单写目录内的临时 PNG（仅视觉验收，拉回核验后经 fileops 确认门删除，不抢前台）
- `tools/agent-transfer.py push|pull <源> <目标>` — Agent 侧传输驱动，自动走计划→令牌→终验流程

每个 `.ps1` 支持自测：status/search/uitree/shot 用 `-SelfTest`，recv/send/fileops 用 `-Mode SelfTest`。uitree/shot 说明：SSH 会话在 Session 0 看不到桌面，工具会经一次性计划任务（创建→启动→注销，无常驻）把自己派发进交互会话执行；窗口截图复制屏幕像素，被遮挡/最小化的窗口截不到，工具不抢前台。

## 快速开始

1. 本地 Windows：装 Tailscale 并加入你的网络；装 OpenSSH Server，专用密钥登录、关密码登录、防火墙只允许 Agent 设备的 Tailscale 地址；Tailscale ACL 把 Agent 设备锁到本机 TCP 22
2. 把 `tools/` 拷到本地电脑任意目录，复制 `config.example.json` 为 `config.json`，填你的 `readRoots` / `writeRoots`
3. Agent 侧：设置环境变量 `AGENT_BRIDGE_HOST`（SSH 别名）、`AGENT_BRIDGE_REMOTE_DIR`（本地电脑上的工具目录），然后推送文件：

```bash
python3 tools/agent-transfer.py push ./file.zip 'C:\AgentBridge\workspace\file.zip'
```

分步教程（含 ACL 示例 JSON、sshd 加固要点、确认门契约）见 [docs/setup.md](docs/setup.md)。

## 实测数据（作者环境，2026-12-24 白天 / 2026-12-25 晚高峰）

自建 DERP 中继上线后白天数据（对照组为绕官方纽约中继的晚高峰数据，条件不同，仅作量级参考）：

| 指标 | 白天实测 | 对照 |
|---|---|---|
| 本地电脑侧中继延迟 | 自建中继 **59ms** | 官方纽约中继 259ms |
| SSH echo 往返 | 约 **2.8s** | 中继上线前约 5s |
| 600KB 推送（push） | **36s**，哈希一致 | 一期晚高峰约 3 分 56 秒 |
| 3MB 推送（push） | **138s**（约 24KB/s），哈希一致 | 一期晚高峰约 27 分钟（约 2KB/s） |

晚高峰复测（2026-12-25 晚，家里手机热点接入；文件为拉取 pull 方向，与上表 push 口径不同）：

| 指标 | 晚高峰实测 | 白天对照 |
|---|---|---|
| 本地电脑侧中继延迟 | 自建中继 **219ms**（官方东京中继 111.9ms 成最近中继） | 自建中继 59ms |
| SSH echo 往返 | 平均约 **4.4s** | 约 2.8s |
| 600KB 拉取（pull） | **39.1s**（15.3KB/s），SHA256 一致 | push 36s |
| 3MB 拉取（pull） | **177.6s**（17.3KB/s），SHA256 一致 | push 138s（约 24KB/s） |

晚高峰全面变慢但全程无断连、哈希全对：瓶颈在手机热点到中继的接入路径，不在 DERP 服务本身（服务器侧中继延迟仍为亚毫秒级）。诚实说明：云端 Agent 的出口位置不在自己掌控时，那一段绕路中继治不了；工具层保证的是断线不丢、不重来、写操作有门禁，不是带宽。成熟度定位 v0.x 实战案例：核心链路真机验收过，安装仍是手动步骤，无一键脚本。

## 版本对应

- 仓库 **v0.3.0** = 工具层 **2.1.0**（`tools/common.ps1` 中 `$BridgeVersion`，每个工具的 JSON 输出带 `version` 字段）
- 一期工具层 1.1.0（状态/搜索/分块续传）；二期 2.0.0 新增白名单、确认门、审计、每块哈希、配置化；三期 2.1.0 新增 uitree 控件树只读与 shot 按需截图（白名单内临时文件）

## 路线图

- [x] 一期：状态/搜索/分块续传
- [x] 二期：白名单、确认门、审计日志、每块哈希、配置化
- [x] 晚高峰速度复测（实测数据表已补，手机热点场景）
- [x] 三期：UI 控件树文本（替代多数截图）、按需截图
- [ ] 上层模块适配：统一调用、健康检查、并发锁
- [ ] 一键安装脚本

## License

MIT © Jasper
