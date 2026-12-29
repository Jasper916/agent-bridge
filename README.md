# agent-bridge

**给云端 Agent（智能体，下文统一称 Agent）的本地电脑接入方案**：云端 Agent 经 Tailscale 私人网络 + SSH 密钥 + 一组固定工具，远程操作本地 Windows 电脑。工具层是**编排纪律与防误操作层，不是安全边界**：持钥者等同该 Windows 用户（见「安全模型」），这套东西防的是误操作与无记录，不是防持钥的恶意/被注入 Agent。

版本 **v0.4.0**（工具层内部版本 2.2.0，见下方对应关系）。作者：Jasper（网络安全边界安全运营）。这套方案来自真实日常使用：云端 Agent 需要远程跑本地脚本、传文件、查状态；SSH 本身就是整台电脑的 shell，与其每次现拼命令、靠口头规矩约束，不如把常用动作收敛成一组固定工具：参数结构化、白名单（allowlist）与确认门防手滑、调用留审计。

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
    B --> C["工具层（本仓库，编排纪律）<br/>status / search / recv / send / fileops / grant / approval / uitree / shot<br/>JSON 进出 · 无常驻 · 无监听端口"]
    C --> D["白名单目录<br/>读/写分开配置"]
    A -.->|"可选：自建 DERP 中继<br/>治链路绕远"| B
```

- **连接层**：Tailscale 组网 + SSH 密钥登录；ACL 把 Agent 设备对本地电脑的访问锁死在 22 端口（可选自建 DERP 时另需放行 Agent 到 DERP 主机的 TCP 3443，见 docs/setup.md 第 7 节）；吊销删密钥（并视情况把设备移出 tailnet）
- **工具层**：一组 PowerShell 脚本 + 一个 Python 传输端，固定工具、结构化 JSON、自带自测与版本号，执行完即退出
- **中继层（可选）**：链路绕远时可在自己的云服务器自建 DERP 中继（官方 derper + `--verify-clients`），只服务自己的设备。部署见姊妹仓库 [agent-magic-guide 的 DERP 章节](https://github.com/Jasper916/agent-magic-guide/blob/main/references/derp.md)——那边是网络层（自建节点与中继），本仓库是 Agent 基础设施层（手脚与操作纪律）

## 安全模型（威胁模型先说清）

**这不是安全边界。** ACL 只开 22 + 密钥登录，意味着持钥者可以 `ssh 主机 "任意 PowerShell"`、用 scp 把文件写到该用户可写的任意位置，完全绕过下面的白名单、确认门与审计。**持钥者等同该 Windows 用户**——把密钥给谁，就等于把这个用户账号的命令行给谁。工具层防的是：按约定调用的 Agent 参数写错、手滑越界、覆盖/删除前没看清计划、事后无记录可查。它不防恶意或被提示注入的持钥 Agent；真要防，后者需要 sshd `ForceCommand` 固定分发器 + 禁止 scp 直达（已列入路线图，当前未实现）。

在这个定位下，各道「防线」的实际含义：

| 防线 | 做法与实际效力 |
|---|---|
| 网络 | 私人组网，不暴露公网端口；ACL 最小化（对本地电脑仅 SSH 22；可选自建 DERP 时 Agent 到 DERP 主机另开 TCP 3443）。这是真控制 |
| 身份 | SSH 专用密钥，密码登录关闭，新设备手动审批；吊销删密钥（并视情况把设备移出 tailnet）。这是真控制 |
| 路径 | 目录白名单：读、写分开配置（必须绝对路径），白名单外与相对路径结构化拒绝；路径先规范化，词法 `..` 穿越逃不出去（白名单内 junction/symlink 指向外部不解析，别把 junction 放进白名单）。只约束走工具的调用 |
| 写操作 | 两步确认门：先 Plan（计划步）返回计划 + 一次性令牌，带令牌才 Execute（执行步）；令牌绑定动作、目标与计划摘要（写=size+内容哈希+overwrite，删=size+mtime；计划后文件被换/目标出现消失即与新状态不匹配）、限时（默认 600 秒）、单次使用不可重放。令牌库加文件锁防并发，等锁约 5 秒仍拿不到时**失败关闭**（铸造报错、校验拒绝，不无锁继续）；令牌以明文存在工具目录 `.state/`，能读该目录者可在有效期内重放；重新 Plan **不会撤销**旧令牌，旧令牌在过期前只要摘要仍匹配就仍可用。**令牌只证明调用程序见过计划，不证明人批准过**——覆盖已有文件、删除文件，上层必须先向人确认（`agent-transfer.py` push 覆盖时默认停下，加 `--yes-overwrite` 才继续，且只应在人确认后加；pull 覆盖 Agent 侧本地已有文件**没有**这道停顿，见已知限制） |
| 敏感读 | uitree 读任意窗口的控件类型/名称/AutomationId/类名/矩形与窗口标题（名称等字段封顶 200 字，不受 readRoots 约束）、shot 截窗口/主屏全屏像素、search `-Text` 返回命中行内容（限 readRoots 内、含隐藏/系统文件、单行封顶 500 字）、status 暴露主机名、磁盘容量、进程数、关键服务状态与 TCP/UDP 监听端口。这些是数据外带面，工具内**没有人工确认门**，调用即返回；上层只应在人要求或同意验收时调用，结果按敏感数据处理、不外发 |
| 审计 | 主要调用记一行 JSON 日志（时间/工具/参数摘要/结果，含被拒记录），按大小轮转并封顶（保留天数 + 最多 5 份轮转文件），不记文件内容与凭据；但参数摘要含路径、窗口标题与 search 的 Pattern（不含 `-Text` 内容本身），日志本身按敏感运营数据保管、不要外发。**尽力而为**：SelfTest 不记；审计写失败不阻断工具调用，但会写 stderr 不静默吞；持钥者可绕过工具不留痕、也可删日志，所以审计是运营记录不是取证证据 |
| 传输完整性 | 128KiB（131072 字节）分块、每块 SHA256、断点续传只补坏块/缺块、整文件哈希终验 |

明确不做：不新增公网链接、不装常驻服务、不开新监听端口；uitree/shot 只读不注入输入。不声称「不开 shell」——SSH 本身就是 shell，本仓库只是给它配了一套守规矩的工具。

## 工具清单

- `tools/status.ps1 [-SelfTest]` — 主机名/开机时长/CPU/内存/磁盘/进程数/TCP+UDP 监听端口/关键服务（sshd、Tailscale）状态，JSON
- `tools/search.ps1 [-Root <目录，默认第一个 readRoot>] [-Pattern <通配，默认 *>] [-Text <内容>] [-Max <条数，默认200，钳制1–10000>] [-SelfTest]` — 白名单内文件搜索（含隐藏/系统文件；结果带 `truncated` 标记，`count` 是返回条数不是总数；`-Text` 纯子串匹配、扫全部匹配文件、命中行封顶 500 字）
- `tools/recv.ps1 -Mode Query -Id <内容sha256> -Dest <绝对路径> -Size <字节> [-ChunkSize 131072，范围1024–16777216] -Sha256 <载荷sha256> [-ChunkHashes <逗号分隔>|-ChunkHashesFile chunk-hashes.txt|chunk-hashes-<id>-<载荷sha>-<16hex>.txt] [-Encoding none|gzip -OrigSize <原大小> -OrigSha256 <同Id>]` / `-Mode Finalize -Id <同上> -ConfirmToken <令牌> [-GrantToken <grant令牌>]` / `-Mode SelfTest` — push 接收端（Query=计划，Finalize 按 Query 存下的 meta 组装终验落地，不再传 Dest/Size/Sha256；gzip 时 Size/Sha256 描述压缩载荷、Id=OrigSha256，解压精确大小上限防压缩炸弹；staging 根/目录/块/meta 为链接时 `staging_link` 拒绝）
- `tools/send.ps1 -Mode Split -Path <绝对路径> [-ChunkSize 131072，范围1024–16777216] [-Compress 0|1]` / `-Mode Hash -Path <绝对路径>` / `-Mode Cleanup -Id <sha256>` / `-Mode SelfTest` — pull 发送端（Split 切块进 staging 并返回逐块哈希，`-Compress 1` 时可压缩文件先 gzip 再切块；Hash 只回 size/sha256 供增量跳过；Cleanup 删 staging 且不递归跟随链接）
- `tools/fileops.ps1 -Mode PlanDelete|Delete -Path <文件> [-ConfirmToken <令牌>] [-GrantToken <grant令牌>]` / `-Mode SelfTest` — 受确认门保护的删除（目录删除直接拒绝；计划含 size/mtime 供人确认）
- `tools/grant.ps1 -Mode PlanGrant [-Actions write,delete] [-ScopeRoots <分号分隔目录>] [-TtlSec 3600] [-MaxUses 20] [-ApprovalMode each|first]` / `-Mode IssueGrant <同规格参数> -ConfirmToken <令牌>` / `-Mode Revoke -GrantToken <令牌>` / `-Mode List` / `-Mode SelfTest` — grant 限额令牌发放（两步门）；config `grantMode=off` 默认，`required` 时写/删须有效 grant（白名单子集范围+有效期+次数上限，账本只存哈希）。防误操作/配额纪律，非安全边界
- `tools/approval.ps1 -Mode SelfTest|TestPopup|TestPopupDirect` — 带外审批弹窗内层；config `approvalMode=off` 默认 / `shadow` 只记审计 / `required` 删除与覆盖写须桌面弹窗批准（中文界面，拒绝默认焦点、超时=拒绝、批准绑计划摘要）。同 Windows 用户防误操作，非安全边界；派发通道被终端策略拦截时 fail-closed
- Git 证据：recv Finalize / fileops Delete 回执附 `evidence`（Git 本身采集状态/diff 统计，默认开、diff 正文默认关，永不阻塞写操作，降级带原因码）
- `tools/uitree.ps1 [-ProcessName <进程名>] [-WindowTitle <标题子串>] [-MaxDepth 6，钳制1–12] [-MaxNodes 500，钳制1–5000] [-SelfTest]` — UI Automation 控件树只读 JSON（类型/名称/AutomationId/类名/矩形），替代多数截图做验收（敏感读，见安全模型）。无选择器=前台窗口；标题纯子串匹配（通配符不生效）；多窗口命中取第一个
- `tools/shot.ps1 [-ProcessName <进程名>] [-WindowTitle <标题子串>] [-FullScreen] [-OutPath <绝对路径.png>] [-SelfTest]` — 按需截图到白名单写目录内的新临时 PNG（默认落第一个 writeRoot 的 `.agent-bridge-tmp\` 子目录；显式 `-OutPath` 已存在时拒绝覆盖、必须 `.png` 后缀。无选择器=前台窗口，`-FullScreen`=主显示器且忽略窗口选择器；最小化窗口拒绝出图。仅视觉验收，拉回核验后经 fileops 确认门删除，不抢前台；敏感读，见安全模型）
- `tools/agent-transfer.py push|pull <源> <目标> [--host <别名>] [--remote-dir <工具目录>] [--ssh-config <路径>] [--yes-overwrite（仅push）] [--grant-token <令牌>（仅push）] [--no-compress] [--no-mux] [--max-chunks N]` — Agent 侧传输驱动（Python 3.8+），自动走计划→令牌→终验流程；push 覆盖已有文件时默认停下等人工确认（`--yes-overwrite`），pull 覆盖本地已有文件无此停顿（验哈希后原子替换，上层先确认）；`--grant-token`（或环境变量 `AGENT_BRIDGE_GRANT_TOKEN`）供 `grantMode=required` 时携带 grant；`--no-compress` 关 gzip 载荷压缩，`--no-mux`（或 `AGENT_BRIDGE_NO_MUX`）关 SSH 连接复用；批量 scp 每组 16 块、只尝试一次，失败立即回退逐块（push 先重查已落地块跳过）；`--max-chunks` 是模拟中断的测试开关（跳过 Finalize/Cleanup，staging 残留）。配置也可走环境变量 `AGENT_BRIDGE_HOST`/`AGENT_BRIDGE_REMOTE_DIR`/`AGENT_BRIDGE_SSH_CONFIG`，`--help` 有完整说明。进度行走 stdout，最后一行是 JSON 结果；失败退出码非零、错误走 stderr

每个 `.ps1` 支持自测：status/search/uitree/shot 用 `-SelfTest`，recv/send/fileops/grant/approval 用 `-Mode SelfTest`；`ok:false` 时退出码非零（CI 同时校验 JSON 的 `ok` 与退出码）。**SelfTest 只验脚本能加载+白名单/路径逻辑自检，不验 config、不验桌面派发、不验传输**——真验收照 [docs/setup.md](docs/setup.md) 清单逐项做。uitree/shot 说明：SSH 会话在 Session 0 看不到桌面，工具会经一次性计划任务（创建→启动→停任务并注销，无常驻）把自己派发进交互会话执行，任务动作直连 `powershell.exe -File "<脚本>" -Inner -ArgsFile "<.state 下 JSON>"`，调用方数据只走 JSON 参数文件、不拼命令行；60 秒无结果报 `dispatch_timeout`。窗口截图复制屏幕像素，被遮挡窗口会把遮挡物截进去、最小化窗口拒绝出图，工具不抢前台；混合 DPI 多显示器下矩形可能偏移，工具不做校正。派发以 SSH 登录用户（`$env:USERNAME`）的交互会话运行：SSH 登录用户与桌面用户不同、锁屏、无人登录时派发会超时失败；超时后内层若已在跑，停任务是尽力而为，可能在 `.state/` 留下迟到结果文件、或在目标路径留下迟到截图，事后应检查清理。

**已知限制（如实）**：同一文件内容（同一 Id）的并发传输/同目标并发写未做互斥，上层应单飞调用；单文件块数上限 999999（驱动固定 128KiB 分块时约 122GiB，超限前置拒绝）；staging 是完整副本——电脑侧在工具目录 `.staging/<sha256>/`，Agent 侧在驱动同目录 `.staging/push-<sha256>/`（主要留哈希清单）与 `.staging/pull-<sha256>/`（留分块）。push/pull 成功后自动清理（pull 的远端 Cleanup 失败只告警、副本留电脑侧），放弃/中断/`--max-chunks` 的传输会留残留需手动删。磁盘峰值：接收侧组装时 staging 分块与组装临时文件并存，约需两份文件大小的额外空间（覆盖时旧文件另计），发送侧 staging 约一份；令牌默认 600 秒过期，驱动在慢链路下（约 480 秒后）会自动续签，但若把 `confirmTokenTtlSec` 调到远小于传输时长仍可能过期（重跑即续传）；pull 覆盖 Agent 侧本地已有文件无人工确认门（验哈希后才原子替换，失败不毁原文件，但上层应先向人确认）；工具层要求 Windows PowerShell 5.1（`powershell.exe`），pwsh 7 未测；scp 依赖现代 OpenSSH 的 SFTP 模式处理含空格路径，老版本 scp 协议下工具目录/目标路径避免空格与特殊字符。staging 链接防护是检查时点防护：Query/Finalize/Split/Cleanup 会拒绝 staging 根/`<id>` 目录/块/meta/payload 为 symlink/junction，清理只删链接本身不递归跟随；但驱动 scp 发块发生在 Query 检查之后，同用户进程在检查后预埋同名块链接仍可能让 scp 写穿（Finalize 会拒绝读/清理，写穿已发生）——真隔离需 ForceCommand/禁 scp 直达（路线图）。模式字段（grantMode/approvalMode/evidenceMode）写错 fail-safe 回退并以 stderr `config_warning` + 回执 `configWarnings`（recv/fileops/status）出声，其余工具只有 stderr；数值字段仍钳制不警告。Git 证据对含特殊字符（引号/换行）文件名的 porcelain 引号路径匹配可能漏报 fileStatus，未跟踪/被忽略目标的 diff 为空（靠 porcelain/check-ignore 判定，`targetIgnored`/`fileStatus=ignored` 标明）。工具目录说明见 [tools/README.md](tools/README.md)。

## 快速开始

1. 本地 Windows：装 Tailscale 并加入你的网络；装 OpenSSH Server，专用密钥登录、关密码登录、防火墙只允许 Agent 设备的 Tailscale 地址；Tailscale ACL 把 Agent 设备对本机的访问锁到 TCP 22（分步见 [docs/setup.md 第 1–2 节](docs/setup.md#1-tailscale-组网与-acl)）
2. 把 `tools/` 拷到本地电脑的目录（建议普通路径；uitree/shot 派发本身对空格/`&`/`%` 安全——任务动作是加引号的 `powershell.exe -File "<脚本>" -Inner -ArgsFile "<JSON>"`，调用方参数只走 `.state` 下的 JSON 文件，不拼命令行），复制 `config.example.json` 为 `config.json`，填你的 `readRoots` / `writeRoots`
3. Agent 侧：设置环境变量 `AGENT_BRIDGE_HOST`（SSH 别名）、`AGENT_BRIDGE_REMOTE_DIR`（本地电脑上的工具目录），然后推送文件（下例目标目录须已包含在你的 `writeRoots` 内，示例配置正是如此）：

```bash
python3 tools/agent-transfer.py push ./file.zip 'C:\AgentBridge\workspace\file.zip'
```

分步教程（含 ACL 示例 JSON、sshd 加固要点、确认门契约）见 [docs/setup.md](docs/setup.md)。

## 实测数据（作者环境，2026-12-24 白天 / 2026-12-25 晚高峰热点 / 2026-12-26 家里宽带上午与晚高峰）

口径注：文件大小与速率按 1024 进制复算（如 600KB÷35.8s≈16.8KB/s），速率是标称大小除以所列耗时，未单列建连/组装等开销；SSH echo 是新建 SSH 连接执行 echo 的墙钟（含建连与远端 shell 启动，不是 ICMP 往返）；中继延迟为 `tailscale netcheck` 的最近/指定中继延迟，不等于实际承载流量的中继。不同日期、方向（push/pull）、接入方式（公司网/热点/家里宽带）之间只作量级对照，不作严格 A/B。

自建 DERP 中继上线后白天数据（2026-12-24；对照组为绕官方纽约中继的晚高峰数据，条件不同，仅作量级参考）：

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

2026-12-25 热点晚高峰全面变慢但全程无断连、哈希全对。归因只能到推测级：当晚本地电脑侧最近中继是官方东京（111.9ms，自建 219ms），实际承载流量的是哪个中继当晚未确认，自建 DERP 未必在路径上；变慢更像手机热点接入路径与晚高峰拥塞，但没有当晚的路径记录支撑更强的结论。

家里宽带复测（2026-12-26 上午，新装 300M 单宽带，电脑 WiFi 接入、单线程测速口径，网线多线程复测待办）：下行单线程峰值约 238Mbps（是峰值不是均值，波动明显，WiFi+单线程低估，不能据此判宽带是否达标；远高于百兆线卡死的约 94Mbps），到东京节点 TCP 建连约 190–250ms、自建中继延迟 187.7ms（当时最近中继为纽伦堡 148.3ms）、SSH echo 平均约 3.7s、600KB 拉取（pull）35.8s（16.8KB/s）SHA256 一致。当次观察比手机热点稳（节点无 Timeout），但出境路径延时仍明显高于公司网。注意 238Mbps 是**下行**，pull 是电脑向云端发数据、走**上行**，上行未测，不能拿下行峰值直接证明带宽不是瓶颈；只能说 16.8KB/s（约 0.14Mbps）远低于下行峰值、且延时指标指向路径绕行，归因为推测级。

家里宽带晚高峰复测（2026-12-26 20:54–21:00，同一宽带、电脑 WiFi 接入，信号 90%、协商速率约 1.4Gbps）：

| 指标 | 晚高峰实测 | 同日上午对照 |
|---|---|---|
| ping 网关 / 223.5.5.5（各 10 次） | 平均 **2.4ms / 8.5ms**，均 0 丢包 | — |
| 东京节点 TCP 建连（各 3 次） | 443：204/216/1199ms（一次尖峰）；8443：210–221ms；无 Timeout | 约 190–250ms |
| 中继延迟（netcheck） | 最近中继纽伦堡 148ms；自建 tokyo-self **159.7ms**；官方东京 228.3ms | tokyo-self 187.7ms |
| SSH echo 往返（3 次） | 5.32/5.01/3.75s，平均约 **4.7s** | 约 3.7s |
| 600KB 拉取（pull） | **49.6s**（12.1KB/s），SHA256 一致 | 35.8s（16.8KB/s） |

2026-12-26 晚高峰本地段依然干净（网关与国内 DNS 延时低、0 丢包，WiFi 信号强），节点建连除一次 443 尖峰（1199ms）外稳定、无热点时的 Timeout；但 SSH echo 平均比上午高约 27%（4.7s 对 3.7s）、pull 耗时高约 38%（49.6s 对 35.8s，速率低约 28%），而 tokyo-self 延迟反而比上午低（159.7ms 对 187.7ms）。本地段证据不支持家里 WiFi/网关是主因，但不能排除宽带上行或运营商出境段在晚高峰拥塞（上行未测）；更像出境路径与云端侧中继绕行（当晚电脑侧 home 中继为旧金山、云端 Agent 侧为纽约，无直连）的叠加，此为推测级归因。

诚实说明：云端 Agent 的出口位置不在自己掌控时，那一段绕路中继治不了；工具层提供的是断线不丢、不重来、写操作有门禁，不是带宽。成熟度定位 v0.x 实战案例：核心链路真机验收过，安装与升级仍是手动步骤，无一键脚本（升级见 [docs/setup.md 第 8 节](docs/setup.md#8-升级与回滚)）。

## 版本对应

- 仓库 **v0.4.0** = 工具层 **2.2.0**（阶段1：连接复用/压缩/增量、grant 限额令牌、减调用、Git 证据、带外审批；grant/approval 默认 off；`tools/common.ps1` 中 `$BridgeVersion`，每个工具 JSON 带 `version`，驱动同版本且入口校验远端版本不一致时告警）
- 仓库 v0.3.3 = 工具层 2.1.3
- 仓库 v0.3.2 = 工具层 2.1.2；仓库 v0.3.1 = 工具层 2.1.1（未发布，修复并入 v0.3.2）；仓库 v0.3.0 = 工具层 2.1.0。升级/回滚步骤见 [docs/setup.md 第 8 节](docs/setup.md#8-升级与回滚)（云端驱动与电脑侧工具层同批升级）
- 一期工具层 1.1.0（状态/搜索/分块续传）；二期 2.0.0 新增白名单、确认门、审计、每块哈希、配置化；三期 2.1.0 新增 uitree 控件树只读与 shot 按需截图（白名单内临时文件）；2.1.1 为 P0 修复（表述诚实化、shot 默认路径与拒覆盖、注入/穿越修复、审计补齐）；2.1.2 为 12 维审查修复（令牌绑计划摘要+加锁、传输驱动注入/穿越/覆盖保护、哈希清单走文件、结构件补齐）；2.1.3 修交互会话派发；2.2.0 阶段1安全大批四步（见 [CHANGELOG.md](CHANGELOG.md)）

## 路线图

- [x] 一期：状态/搜索/分块续传
- [x] 二期：白名单、确认门、审计日志、每块哈希、配置化
- [x] 晚高峰速度复测（实测数据表已补，手机热点场景）
- [x] 三期：UI 控件树文本（替代多数截图）、按需截图
- [ ] 真边界改造：sshd `ForceCommand` 固定分发器（密钥只能调工具层）+ 禁止 scp 直达任意路径——在此之前工具层只是编排纪律，不是安全边界
- [x] 阶段1安全大批（grant/减调用/Git 证据/带外审批，默认 off）+ 传输小批（连接复用/压缩/增量）
- [ ] 上层模块适配：统一调用、健康检查、并发锁
- [ ] 一键安装脚本

## License

MIT © Jasper
