# 部署教程

目标：云端 Agent 经 Tailscale + SSH 密钥 + 本仓库工具层，操作本地 Windows 电脑。
全程手动步骤，熟手约 30–60 分钟，第一次摸 OpenSSH/Tailscale 请预留半天。前提：本地电脑 Windows 10/11 + Windows PowerShell 5.1（系统自带 `powershell.exe`；pwsh 7 未测，uitree/shot 的 UI Automation 在 pwsh 下可能加载失败）；Agent 侧 Python 3.8+ 与 OpenSSH 客户端（`ssh`/`scp`，现代版本默认 SFTP 模式）；云端 Agent 能接入 Tailscale（见 README「复现门槛」）。

先说清定位：**工具层是编排纪律/防误操作层，不是安全边界。持钥者等同该 Windows 用户**，可直接 `ssh` 跑任意命令绕过白名单、确认门与审计。下面每一步的加固管的是网络与身份（真控制），工具层管的是按约定调用时不手滑、留记录。

## 1. Tailscale 组网与 ACL

1. 本地电脑装 Tailscale 并登录加入你的 tailnet
2. 云端 Agent 的设备加入同一 tailnet（作者环境为 Muse 平台的 Tailscale 接入；其他 Agent 按其平台方式适配）
3. Tailscale 管理后台开启**新设备手动审批**，避免陌生设备混入
4. 给 Agent 设备打标签（如 `tag:agent`），在 Access Controls 里把它的权限锁死到本地电脑的 SSH 端口。示例（把 IP 换成你本地电脑的 Tailscale 地址）：

```json
{
  "tagOwners": {
    "tag:agent": ["autogroup:admin"]
  },
  "grants": [
    {
      "src": ["autogroup:member"],
      "dst": ["autogroup:self"],
      "ip": ["*"]
    },
    {
      "src": ["tag:agent"],
      "dst": ["100.x.y.z"],
      "ip": ["tcp:22"]
    }
  ]
}
```

要点：你自己的设备之间全放行；Agent 设备只能碰本地电脑的 22 端口，其他端口与设备一律不通。**改 ACL 前先把现有整表复制备份**（Access Controls 页面是整表替换，写错可能把自己所有设备锁在外面；锁死时用 Tailscale 管理后台的网页登录改回，不要只依赖 tailnet 内访问）。

## 2. 本地电脑 sshd 加固

1. 安装 OpenSSH Server（Windows 可选功能，或 Win32-OpenSSH 压缩包），sshd 设为开机自启
2. 为 Agent 生成**专用** SSH 密钥对（与你其他密钥分开，如 `ssh-keygen -t ed25519 -f agent-bridge`），公钥写入本地电脑的 `authorized_keys`；私钥只放在 Agent 侧，绝不经聊天工具传递。**头号卡点**：如果 SSH 登录的是管理员账户，Win32-OpenSSH 默认读的是 `C:\ProgramData\ssh\administrators_authorized_keys`，不是用户目录下的 `.ssh\authorized_keys`，且该文件权限必须只允许 Administrators 与 SYSTEM（否则 sshd 静默拒绝）；普通用户才读 `%USERPROFILE%\.ssh\authorized_keys`
3. 先在 Agent 侧手动 `ssh` 登录一次确认密钥可用并接受主机指纹（驱动用 BatchMode，不会弹密码/指纹确认，没预置好会直接失败）；确认密钥登录成功后，关闭密码登录（`PasswordAuthentication no`），改 `sshd_config` 前先备份原文件，改完重启 sshd 服务再验一次密钥登录。更严可加 `ListenAddress` 只监听 Tailscale 地址
4. Windows 防火墙：安装 OpenSSH 时自动建的 sshd 入站规则默认放行所有来源，必须改成只允许 Agent 设备的 Tailscale 地址（或删掉宽松规则自建一条限定来源的），否则「不暴露公网端口」不成立
5. 救援路径：保留本地物理登录；密钥丢失时在本地改回配置即可。吊销 Agent 权限 = 删除它的公钥（并视情况把整台设备移出 tailnet）。再次提醒：这把专用密钥 = 该 Windows 用户的完整命令行，只给可信的 Agent 环境

## 3. 部署工具层

1. 把仓库 `tools/` 整个拷到本地电脑的目录（如 `C:\AgentBridge\tools`；建议普通路径。uitree/shot 的交互会话派发对路径含空格/`&`/`%` 安全——任务动作是加引号的 `powershell.exe -File "<脚本>" -Inner -ArgsFile "<JSON>"`，两条路径均为工具控制，调用方参数只走 `.state` 下的 JSON 文件，不拼命令行）
2. 复制 `tools/config.example.json` 为同目录 `config.json`，按你的目录改：

```json
{
  "readRoots": ["C:\\AgentBridge\\workspace", "D:\\shared\\readonly"],
  "writeRoots": ["C:\\AgentBridge\\workspace"],
  "auditLog": "logs\\audit.jsonl",
  "auditMaxBytes": 5242880,
  "auditRetentionDays": 30,
  "confirmTokenTtlSec": 600
}
```

- `readRoots`：search/send 可读范围；`writeRoots`：传输落地、删除与 shot 截图的可写范围，建议写范围小于读范围。两个数组都必须非空、且每项是绝对路径（相对路径、空字符串、空数组会被配置校验拒绝，工具报 `config_missing`；连 status/uitree 也要求 config 有效）；**不要把盘根（如 `C:\`）或整个用户目录设为 writeRoot**，那等于把确认门与白名单的防手滑价值清零，也不要把工具目录本身加进 writeRoots（升级走 scp 直传，见第 8 节）；白名单目录里不要放指向外部的 junction/symlink（不解析，会落到白名单外）
- 数值项会被钳制：`confirmTokenTtlSec` 钳到 30–86400 秒（默认 600）、`auditMaxBytes` 最小 65536（默认 5242880）、`auditRetentionDays` 钳到 1–3650（默认 30，只管轮转副本的保留，当前日志按大小轮转）。`auditLog` 相对路径按工具目录解析、也可写绝对路径；日志含路径/窗口标题，按敏感数据保管
- 注意敏感读不在白名单内：uitree 读任意窗口控件名/AutomationId/标题、shot 截窗口/全屏像素、status 暴露主机名/磁盘/进程数/监听端口，都不受 `readRoots` 约束且无人工确认门（见 [README「安全模型」](../README.md#安全模型威胁模型先说清)敏感读一行）；search `-Text` 返回命中行内容，限 `readRoots` 内
- `config.json`、`.staging/`、`.state/`、`logs/` 已在 `.gitignore` 中，**不要提交**真实配置与日志（把 `auditLog` 改到自定义路径时自行确认它也不进仓库）
3. 逐个自测（在本地电脑 PowerShell 里）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\status.ps1 -SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\search.ps1 -SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\recv.ps1 -Mode SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\send.ps1 -Mode SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\fileops.ps1 -Mode SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\uitree.ps1 -SelfTest
powershell -NoProfile -ExecutionPolicy Bypass -File .\shot.ps1 -SelfTest
```

每个都应输出一行 JSON 且 `"ok":true`、退出码为 0（`ok:false` 时退出码非零）。注意 SelfTest 只验脚本能加载与白名单/路径逻辑自检，**不验 config 是否正确、不验桌面派发、不验传输**；七个 ok 不等于部署完成，必须再过第 6 节验收清单。

## 4. Agent 侧调用

Agent 侧通过 SSH 调用工具，命令形如：

```bash
ssh <本地电脑别名> "powershell -NoProfile -ExecutionPolicy Bypass -File \"C:\AgentBridge\tools\status.ps1\""
```

文件传输用仓库自带驱动（自动走确认门与哈希终验）：

```bash
export AGENT_BRIDGE_HOST=<本地电脑别名>
export AGENT_BRIDGE_REMOTE_DIR='C:\AgentBridge\tools'
python3 tools/agent-transfer.py push ./file.zip 'C:\AgentBridge\workspace\file.zip'   # 云端 → 本地
python3 tools/agent-transfer.py pull 'C:\AgentBridge\workspace\out.zip' ./out.zip     # 本地 → 云端
```

注意：push 的目标路径必须落在 `writeRoots` 内（目标父目录不存在时 Finalize 会自动创建，仍在 writeRoot 之内），pull 的源路径必须落在 `readRoots` 内，否则被结构化拒绝（`not_allowlisted`）；远端路径必须写绝对 Windows 路径（相对路径驱动直接报错）。push 若会覆盖已有文件，驱动默认停下（不发任何块）要求人工确认；人确认后加 `--yes-overwrite` 重跑，会按已有块续传。**pull 覆盖 Agent 侧本地已有文件没有这道停顿**：驱动验完整文件哈希后原子替换（失败不毁原文件），上层调用前应先确认本地目标可覆盖。驱动参数（`--host`/`--remote-dir`/`--ssh-config`/`--max-chunks` 测试开关）与环境变量见 `agent-transfer.py --help` 与 [README 工具清单](../README.md#工具清单)。

## 5. 确认门契约（写/删操作）

落地写与删除是两步流程，编排层（Agent）必须遵守：

1. **Plan 步**：`recv.ps1 -Mode Query` 或 `fileops.ps1 -Mode PlanDelete -Path <文件>` 返回计划 JSON，含一次性 `confirmToken`；传输计划还带 `overwrite` 标记
2. **Execute 步**：`recv.ps1 -Mode Finalize` / `fileops.ps1 -Mode Delete` 必须带回该令牌才执行；无令牌返回 `confirm_required` 且不执行

令牌绑定动作、目标与计划摘要（写=size+内容哈希+overwrite 标记，删=size+mtime）、默认 600 秒过期、单次使用不可重放；计划后目标文件被替换、或目标从无到有（overwrite 状态变化），旧令牌与新状态不匹配、必须重新 Plan 并重新向人确认。注意三点实现口径：重新 Plan 不撤销旧令牌（过期前摘要仍匹配就仍可用）；令牌明文存在工具目录 `.state/confirm-tokens.json`，能读该目录者可重放；令牌库文件锁等约 5 秒拿不到时失败关闭（铸造报错、校验拒绝，重试即可）。执行步在真正落地/删除前消费令牌：Finalize 组装验哈希后、Move 前消费，Delete 在删除前消费——若 Move/删除本身失败（如文件被占用），令牌已烧掉，须重新 Plan。目录删除被直接拒绝，只允许删单个文件。

**令牌证明的是调用程序见过计划，不证明人批准过。** 覆盖已有文件、删除文件这两类动作，上层必须先把计划（目标、大小、是否覆盖）给人确认，再执行第二步；`agent-transfer.py` 对覆盖已内置这道停顿（`--yes-overwrite`），删除走 fileops 时由上层负责向人确认。

两步之外的例外（声明清楚，不假装全覆盖）：

- **staging 写入/清理**：`recv Query` 建 staging 目录写 `meta.json`、分块经 scp 直达 staging、`send Split` 把源文件切块写 staging、`send Cleanup` 删 staging 目录，都不走确认门。理由：staging 是工具自有临时区（电脑侧工具目录 `.staging/<sha256>/`，内容寻址；Agent 侧驱动同目录 `.staging/push-<sha256>/` 与 `.staging/pull-<sha256>/`），写它不触碰用户文件；真正落到目标路径的 Finalize 才走门禁并做整文件哈希终验。代价：staging 是完整副本，会留存到 Cleanup/Finalize 为止，中断放弃需手动删；接收侧组装时分块与组装临时文件并存，磁盘峰值约两份文件大小
- **shot 截图**：只新建 PNG（默认落第一个 `writeRoot` 的 `.agent-bridge-tmp\`，显式 `-OutPath` 已存在时拒绝覆盖），不覆盖任何已有文件，所以不走确认门；删截图走 fileops 门禁

## 6. 验收清单

- [ ] Agent 设备只能连本地电脑 22 端口（试其他端口应不通；自建 DERP 时到 DERP 主机的 TCP 3443 是唯一额外放行，见第 7 节）
- [ ] 密码登录被拒绝，密钥登录正常
- [ ] 七个工具自测全 `ok`（只证明脚本能加载+逻辑自检，见第 3 节说明）；status 输出 `version` 与驱动版本一致（驱动版本不一致时会告警）
- [ ] 白名单内搜索正常，白名单外路径返回 `not_allowlisted`
- [ ] 用一次性测试文件分别验：无令牌删除被拒且文件仍在；计划→带令牌删除成功；计划后改动文件再带旧令牌删被拒（摘要不匹配）
- [ ] uitree 经 SSH（Session 0 派发）能读到目标窗口控件树；shot 不带 `-OutPath` 能出图（落第一个 writeRoot 的 `.agent-bridge-tmp\`）；`-OutPath` 指向已有文件被拒且原文件未变；验收后截图经 fileops 删除、`.state/` 无残留结果文件
- [ ] push 覆盖已有文件时驱动停下要求确认，加 `--yes-overwrite` 后才完成；pull 到已有本地文件前已人工确认可覆盖
- [ ] 600KB 文件 push/pull 哈希一致；0 字节文件 push/pull 正常；两端 `.staging/` 无残留副本
- [ ] `logs\audit.jsonl` 有主要调用记录，含被拒记录（审计尽力而为，SelfTest 不记）
- [ ] 本地电脑无新增常驻进程与监听端口（sshd/Tailscale 本身除外；工具与一次性计划任务执行完即退出/注销）

## 7. 可选：链路太慢时自建 DERP 中继

若 `tailscale status` 显示中继绕远（如跨洲），可在自己的云服务器自建 DERP 中继，只服务自己的设备。部署步骤、证书与 derpMap 配置见姊妹仓库 [agent-magic-guide 的 DERP 章节](https://github.com/Jasper916/agent-magic-guide/blob/main/references/derp.md)。注意两点：第 1 节 ACL 之外，还要给 Agent 设备补一条到 DERP 主机的 TCP 3443 放行（否则受限设备对 DERP 主机不可见、连不上自建中继；对本地电脑仍只开 22）；收益边界是云端 Agent 出口位置不在你掌控时，那段绕路中继治不了。

## 8. 升级与回滚

云端驱动（`agent-transfer.py`）与电脑侧工具层（`tools/*.ps1`）同批升级，不要混版长期运行：从 ≤2.1.1 升上来时新驱动的非空 push 会被旧 recv 拒绝（不认识 `-ChunkHashesFile`）；2.1.2→2.1.3 传输参数面未变，但混版未做真机验收。升级步骤：

1. 在本地电脑把整个工具目录备份一份（如复制为 `tools-backup-<旧版本>`，含 `config.json`）；确认没有正在进行的传输（`.staging/` 里有残留先处理或记下）
2. 用 scp 把新版全部 `.ps1`（`common/status/search/recv/send/fileops/uitree/shot`）直传覆盖电脑侧工具目录同名文件。**不要**用 `agent-transfer.py push` 传工具文件：工具目录通常不在 `writeRoots` 内，会被 `not_allowlisted` 拒绝；也不要为升级把工具目录加进 `writeRoots`。scp 直传绕过工具层白名单是持钥者本就有的能力（见安全模型），所以这一步应由人确认后执行。不要覆盖 `config.json`，不要动 `.state/`、`.staging/`、`logs/`
3. Agent 侧换上同版本 `agent-transfer.py`
4. 验收：七个 SelfTest 全 `ok`、status 的 `version` 为新版、600KB 文件 push/pull 哈希一致、uitree/shot 经 SSH 各跑一次（派发改动靠这步验，SelfTest 验不了）。可选：两端对 `.ps1` 算 SHA256 逐个比对，确认直传无误
5. 回滚：把备份目录的 `.ps1` scp 传回覆盖、Agent 侧驱动换回旧版，`config.json` 不动；回滚后同样跑第 4 步验收。注意回滚到 ≤2.1.1 时必须同时回滚驱动，否则非空 push 失败
