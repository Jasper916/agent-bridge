# agent-bridge

**给云端 Agent（智能体，下文统一称 Agent）的本地电脑接入方案**：云端 Agent 经 Tailscale 私人网络 + SSH 密钥 + 一组固定工具，远程操作本地 Windows 电脑。工具层是**编排纪律与防误操作层，不是安全边界**：持钥者等同该 Windows 用户（见「安全模型」），这套东西防的是误操作与无记录，不是防持钥的恶意/被注入 Agent。

版本 **v0.3.2**（未发布，12 维审查修复版；工具层内部版本 2.1.2，见下方对应关系）。作者：Jasper（网络安全边界安全运营）。这套方案来自真实日常使用：云端 Agent 需要远程跑本地脚本、传文件、查状态；SSH 本身就是整台电脑的 shell，与其每次现拼命令、靠口头规矩约束，不如把常用动作收敛成一组固定工具：参数结构化、白名单（allowlist）与确认门防手滑、调用留审计。

> **EN summary**: agent-bridge lets a cloud-hosted AI agent operate a local Windows PC over Tailscale + SSH key + a fixed tool layer (structured JSON, directory allowlists, two-step confirm gates, audit log, chunked resumable transfer, UI-tree/screenshot acceptance). The tool layer is orchestration discipline / mistake-proofing, **not** a security boundary: whoever holds the SSH key equals that Windows user. Main docs are in Chinese; `tools/README.md` and code comments are in English.

## 定位：适用与不适用

**适用**：Agent 跑在云端、活儿在本地的场景——云端 Agent 远程派活、手机/聊天工具指挥电脑干活、云端 Agent 调本地工具链。

**不适用**：本地 Agent（WorkBuddy、Codex、豆包桌面版、Antigravity 反重力等）本身就跑在你的电脑上，直接有本地命令行权限，不需要这套，套上纯属多余。

**通用可借鉴部分**：工具层的纪律设计——目录白名单、写/删确认门、审计日志。本地 Agent 权限往往过大（直接全盘 shell），这套防误操作纪律对它们同样有价值，可单独取用；但要清楚它约束的是「按约定调用的 Agent」，不是权限边界。

**复现门槛（如实说明）**：云端侧需要能接入 Tailscale 私人网络。作者环境中这是 Muse 平台能力；换其他云端 Agent，需自行适配接入层（让它能进你的 tailnet 并发起 SSH）。工具层与安全模型与平台无关，可直接复用。

## 问题

- 云端 Agent 每次现拼 PowerShell 命令，输出靠肉眼读文本，出错率高、往返多
- 文件传输一把梭，慢链路一断整包重来
- 权限是全盘的（SSH 密钥即该 Windows 用户），靠口头规矩约束容易手滑越界；干了什么没有统一记录
- 某些远程 MCP 方案把电脑变成工具菜单，功能全，但权限面太宽、还要信任一条带密钥的公网链接（本地 stdio 型 MCP 无此问题）

## 架构

```mermaid
flowchart LR
    A["云端 Agent"] -->|"Tailscale 私人网络<br/>ACL 只开 TCP 22"| B["本地 Windows<br/>sshd 仅密钥登录"]
    B --> C["工具层（本仓库，编排纪律）<br/>status / search / recv / send / fileops / uitree / shot<br/>JSON 进出 · 无常驻 · 无监听端口"]
    C --> D["白名单目录<br/>读/写分开配置"]
    A -.->|"可选：自建 DERP 中继<br/>治链路绕远"| B
```

- **连接层**：Tailscale 组网 + SSH 密钥登录；ACL 把 Agent 设备锁死在本地电脑的 22 端口；吊销删密钥（并视情况把设备移出 tailnet）
- **工具层**：一组 PowerShell 脚本 + 一个 Python 传输端，固定工具、结构化 JSON、自带自测与版本号，执行完即退出
- **中继层（可选）**：链路绕远时可在自己的云服务器自建 DERP 中继（官方 derper + `--verify-clients`），只服务自己的设备。部署见姊妹仓库 [agent-magic-guide 的 DERP 章节](https://github.com/Jasper916/agent-magic-guide/blob/main/references/derp.md)——那边是网络层（自建节点与中继），本仓库是 Agent 基础设施层（手脚与操作纪律）

## 安全模型（威胁模型先说清）

**这不是安全边界。** ACL 只开 22 + 密钥登录，意味着持钥者可以 `ssh 主机 "任意 PowerShell"`、用 scp 把文件写到该用户可写的任意位置，完全绕过下面的白名单、确认门与审计。**持钥者等同该 Windows 用户**——把密钥给谁，就等于把这个用户账号的命令行给谁。工具层防的是：按约定调用的 Agent 参数写错、手滑越界、覆盖/删除前没看清计划、事后无记录可查。它不防恶意或被提示注入的持钥 Agent；真要防，后者需要 sshd `ForceCommand` 固定分发器 + 禁止 scp 直达（已列入路线图，当前未实现）。

在这个定位下，各道「防线」的实际含义：

| 防线 | 做法与实际效力 |
|---|---|
| 网络 | 私人组网，不暴露公网端口；ACL 最小化（仅 SSH 22）。这是真控制 |
| 身份 | SSH 专用密钥，密码登录关闭，新设备手动审批；吊销删密钥（并视情况把设备移出 tailnet）。这是真控制 |
| 路径 | 目录白名单：读、写分开配置（必须绝对路径），白名单外与相对路径结构化拒绝；路径先规范化，词法 `..` 穿越逃不出去（白名单内 junction/symlink 指向外部不解析，别把 junction 放进白名单）。只约束走工具的调用 |
| 写操作 | 两步确认门：先 Plan（计划步）返回计划 + 一次性令牌，带令牌才 Execute（执行步）；令牌绑定动作、目标与计划摘要（写=size+内容哈希+overwrite，删=size+mtime；计划后文件被换/目标出现消失即失效）、限时（默认 600 秒）、单次使用不可重放、令牌库加锁防并发。**令牌只证明调用程序见过计划，不证明人批准过**——覆盖已有文件、删除文件，上层必须先向人确认（`agent-transfer.py` 覆盖时默认停下，加 `--yes-overwrite` 才继续，且只应在人确认后加） |
| 敏感读 | uitree 读任意窗口的控件名/标题（不受 readRoots 约束）、shot 截窗口/主屏全屏像素、search `-Text` 返回命中行内容（限 readRoots 内、含隐藏文件、单行封顶 500 字）、status 暴露主机名与 TCP/UDP 监听端口。这些是数据外带面，工具内**没有人工确认门**，调用即返回；上层只应在人要求或同意验收时调用，结果按敏感数据处理、不外发 |
| 审计 | 主要调用记一行 JSON 日志（时间/工具/参数摘要/结果，含被拒记录），按大小轮转并封顶（保留天数 + 最多 5 份轮转文件），不记文件内容与凭据；但参数摘要含路径与窗口标题，日志本身按敏感运营数据保管、不要外发。**尽力而为**：SelfTest 不记；审计写失败不阻断工具调用，但会写 stderr 不静默吞；持钥者可绕过工具不留痕、也可删日志，所以审计是运营记录不是取证证据 |
| 传输完整性 | 128KB 分块、每块 SHA256、断点续传只补坏块/缺块、整文件哈希终验 |

明确不做：不新增公网链接、不装常驻服务、不开新监听端口；uitree/shot 只读不注入输入。不声称「不开 shell」——SSH 本身就是 shell，本仓库只是给它配了一套守规矩的工具。

## 工具清单

- `tools/status.ps1 [-SelfTest]` — CPU/内存/磁盘/进程/TCP+UDP 监听端口/关键服务状态，JSON
- `tools/search.ps1 [-Root <目录>] [-Pattern <通配>] [-Text <内容>] [-Max <条数，默认200，上限10000>]` — 白名单内文件搜索（含隐藏文件；结果带 `truncated` 标记，`count` 是返回条数不是总数；`-Text` 纯子串匹配、扫全部匹配文件、命中行封顶 500 字）
- `tools/recv.ps1 -Mode Query|Finalize|SelfTest -Id <内容sha256> -Dest <绝对路径> -Size <字节> [-ChunkSize 131072] -Sha256 <同Id> [-ChunkHashes <逗号分隔>|-ChunkHashesFile chunk-hashes.txt] [-ConfirmToken <令牌>]` — push 接收端（Query=计划，Finalize=组装终验落地）
- `tools/send.ps1 -Mode Split|Cleanup|SelfTest [-Path <绝对路径>] [-Id <sha256>] [-ChunkSize 131072]` — pull 发送端（Split 切块进 staging 并返回逐块哈希，Cleanup 删 staging）
- `tools/fileops.ps1 -Mode PlanDelete|Delete|SelfTest -Path <文件> [-ConfirmToken <令牌>]` — 受确认门保护的删除（目录删除直接拒绝；计划含 size/mtime 供人确认）
- `tools/uitree.ps1 [-ProcessName <进程名>] [-WindowTitle <标题子串>] [-MaxDepth 6] [-MaxNodes 500]` — UI Automation 控件树只读 JSON（类型/名称/矩形，深度与节点数封顶），替代多数截图做验收（敏感读，见安全模型）。无选择器=前台窗口；标题纯子串匹配（通配符不生效）；多窗口命中取第一个
- `tools/shot.ps1 [-ProcessName <进程名>] [-WindowTitle <标题子串>] [-FullScreen] [-OutPath <绝对路径.png>]` — 按需截图到白名单写目录内的新临时 PNG（默认落第一个 writeRoot 的 `.agent-bridge-tmp\` 子目录；显式 `-OutPath` 已存在时拒绝覆盖、必须 `.png` 后缀。无选择器=前台窗口，`-FullScreen`=主显示器；最小化窗口拒绝出图。仅视觉验收，拉回核验后经 fileops 确认门删除，不抢前台；敏感读，见安全模型）
- `tools/agent-transfer.py push|pull <源> <目标> [--host <别名>] [--remote-dir <工具目录>] [--ssh-config <路径>] [--yes-overwrite] [--max-chunks N]` — Agent 侧传输驱动（Python 3.8+），自动走计划→令牌→终验流程；push 覆盖已有文件时默认停下等人工确认（`--yes-overwrite`）；`--max-chunks` 是模拟中断的测试开关。配置也可走环境变量 `AGENT_BRIDGE_HOST`/`AGENT_BRIDGE_REMOTE_DIR`/`AGENT_BRIDGE_SSH_CONFIG`，`--help` 有完整说明。进度行走 stdout，最后一行是 JSON 结果；失败退出码非零、错误走 stderr

每个 `.ps1` 支持自测：status/search/uitree/shot 用 `-SelfTest`，recv/send/fileops 用 `-Mode SelfTest`；`ok:false` 时退出码非零（CI 同时校验 JSON 的 `ok` 与退出码）。**SelfTest 只验脚本能加载+白名单/路径逻辑自检，不验 config、不验桌面派发、不验传输**——真验收照 docs/setup.md 清单逐项做。uitree/shot 说明：SSH 会话在 Session 0 看不到桌面，工具会经一次性计划任务（创建→启动→注销，无常驻）把自己派发进交互会话执行；窗口截图复制屏幕像素，被遮挡窗口会把遮挡物截进去、最小化窗口拒绝出图，工具不抢前台；混合 DPI 多显示器下矩形可能偏移，工具不做校正。派发以当前登录用户（`$env:USERNAME`）的交互会话运行：SSH 登录用户与桌面用户不同、锁屏、无人登录时派发会超时失败。

**已知限制（如实）**：同一文件内容（同一 Id）的并发传输/同目标并发写未做互斥，上层应单飞调用；staging 是源/目标文件的完整副本，pull 成功后驱动自动 Cleanup、push 成功后接收端自动清理，放弃的传输会留副本在 `.staging/<sha256>/` 需手动删；传输期间两端各需约一份文件大小的额外磁盘；令牌默认 600 秒过期，驱动在慢链路下会自动续签，但若把 `confirmTokenTtlSec` 调到远小于传输时长仍会过期（重跑即续传）；工具层要求 Windows PowerShell 5.1（`powershell.exe`），pwsh 7 未测；scp 依赖现代 OpenSSH 的 SFTP 模式处理含空格路径，老版本 scp 协议下工具目录/目标路径避免空格与特殊字符。工具目录说明见 [tools/README.md](tools/README.md)。

## 快速开始

1. 本地 Windows：装 Tailscale 并加入你的网络；装 OpenSSH Server，专用密钥登录、关密码登录、防火墙只允许 Agent 设备的 Tailscale 地址；Tailscale ACL 把 Agent 设备锁到本机 TCP 22（分步见 [docs/setup.md 第 1–2 节](docs/setup.md#1-tailscale-组网与-acl)）
2. 把 `tools/` 拷到本地电脑的目录（建议普通路径；uitree/shot 派发本身对空格/`&`/`%` 安全，参数走 `.state` 下的 JSON 文件 + EncodedCommand，不拼命令行），复制 `config.example.json` 为 `config.json`，填你的 `readRoots` / `writeRoots`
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
| 3MB 推送（push） | **138s**（约 22KB/s），哈希一致 | 一期晚高峰约 27 分钟（约 2KB/s） |

晚高峰复测（2026-12-25 晚，家里手机热点接入；文件为拉取 pull 方向，与上表 push 口径不同）：

| 指标 | 晚高峰实测 | 白天对照 |
|---|---|---|
| 本地电脑侧中继延迟 | 自建中继 **219ms**（官方东京中继 111.9ms 成最近中继） | 自建中继 59ms |
| SSH echo 往返 | 平均约 **4.4s** | 约 2.8s |
| 600KB 拉取（pull） | **39.1s**（15.3KB/s），SHA256 一致 | push 36s |
| 3MB 拉取（pull） | **177.6s**（17.3KB/s），SHA256 一致 | push 138s（约 22KB/s） |

晚高峰全面变慢但全程无断连、哈希全对。归因只能到推测级：当晚本地电脑侧最近中继是官方东京（111.9ms，自建 219ms），实际承载流量的是哪个中继当晚未确认，自建 DERP 未必在路径上；变慢更像手机热点接入路径与晚高峰拥塞，但没有当晚的路径记录支撑更强的结论。诚实说明：云端 Agent 的出口位置不在自己掌控时，那一段绕路中继治不了；工具层提供的是断线不丢、不重来、写操作有门禁，不是带宽。成熟度定位 v0.x 实战案例：核心链路真机验收过，安装仍是手动步骤，无一键脚本。

## 版本对应

- 仓库 **v0.3.2**（未发布）= 工具层 **2.1.2**（`tools/common.ps1` 中 `$BridgeVersion`，每个工具的 JSON 输出带 `version` 字段；`agent-transfer.py` 与工具层同版本，版本不一致时驱动会告警）
- 仓库 v0.3.1（未发布）= 工具层 2.1.1；仓库 v0.3.0 = 工具层 2.1.0
- 一期工具层 1.1.0（状态/搜索/分块续传）；二期 2.0.0 新增白名单、确认门、审计、每块哈希、配置化；三期 2.1.0 新增 uitree 控件树只读与 shot 按需截图（白名单内临时文件）；2.1.1 为 P0 修复（表述诚实化、shot 默认路径与拒覆盖、注入/穿越修复、审计补齐）；2.1.2 为 12 维审查修复（令牌绑计划摘要+加锁、传输驱动注入/穿越/覆盖保护、哈希清单走文件、结构件补齐，见 [CHANGELOG.md](CHANGELOG.md)）

## 路线图

- [x] 一期：状态/搜索/分块续传
- [x] 二期：白名单、确认门、审计日志、每块哈希、配置化
- [x] 晚高峰速度复测（实测数据表已补，手机热点场景）
- [x] 三期：UI 控件树文本（替代多数截图）、按需截图
- [ ] 真边界改造：sshd `ForceCommand` 固定分发器（密钥只能调工具层）+ 禁止 scp 直达任意路径——在此之前工具层只是编排纪律，不是安全边界
- [ ] 上层模块适配：统一调用、健康检查、并发锁
- [ ] 一键安装脚本

## License

MIT © Jasper
