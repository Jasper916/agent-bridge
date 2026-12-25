# 部署教程

目标：云端 Agent 经 Tailscale + SSH 密钥 + 本仓库工具层，受控操作本地 Windows 电脑。
全程手动步骤，约 30–60 分钟。前提：本地电脑 Windows 10/11，云端 Agent 能接入 Tailscale（见 README「复现门槛」）。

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

要点：你自己的设备之间全放行；Agent 设备只能碰本地电脑的 22 端口，其他端口与设备一律不通。

## 2. 本地电脑 sshd 加固

1. 安装 OpenSSH Server（Windows 可选功能，或 Win32-OpenSSH 压缩包），sshd 设为开机自启
2. 为 Agent 生成**专用** SSH 密钥对（与你其他密钥分开），公钥写入本地电脑的 `authorized_keys`；私钥只放在 Agent 侧，绝不经聊天工具传递
3. 确认密钥登录成功后，关闭密码登录（`PasswordAuthentication no`），改配置前先备份原文件
4. Windows 防火墙：sshd 入站规则只允许 Agent 设备的 Tailscale 地址
5. 救援路径：保留本地物理登录；密钥丢失时在本地改回配置即可。吊销 Agent 权限 = 删除它的公钥（或整台设备移出 tailnet）

## 3. 部署工具层

1. 把仓库 `tools/` 整个拷到本地电脑任意目录（如 `C:\AgentBridge\tools`）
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

- `readRoots`：search/send 可读范围；`writeRoots`：传输落地与删除可写范围，建议写范围小于读范围
- `config.json`、`.staging/`、`.state/`、`logs/` 已在 `.gitignore` 中，**不要提交**真实配置与日志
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

每个都应输出一行 JSON 且 `"ok":true`。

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

注意：push 的目标路径必须落在 `writeRoots` 内，pull 的源路径必须落在 `readRoots` 内，否则被结构化拒绝（`not_allowlisted`）。

## 5. 确认门契约（写/删操作）

所有写与删除都是两步流程，编排层（Agent）必须遵守：

1. **Plan 步**：`recv.ps1 -Mode Query` 或 `fileops.ps1 -Mode PlanDelete -Path <文件>` 返回计划 JSON，含一次性 `confirmToken`；传输计划还带 `overwrite` 标记，覆盖已有文件时应在执行前向人确认
2. **Execute 步**：`recv.ps1 -Mode Finalize` / `fileops.ps1 -Mode Delete` 必须带回该令牌才执行；无令牌返回 `confirm_required` 且不执行

令牌绑定动作与目标、默认 600 秒过期、单次使用不可重放。目录删除被直接拒绝，只允许删单个文件。

## 6. 验收清单

- [ ] Agent 设备只能连本地电脑 22 端口（试其他端口应不通）
- [ ] 密码登录被拒绝，密钥登录正常
- [ ] 七个工具自测全 `ok`（含 uitree 控件树只读、shot 截图落白名单内临时文件）
- [ ] 白名单内搜索正常，白名单外路径返回 `not_allowlisted`
- [ ] 无令牌删除被拒且文件仍在；计划→令牌删除成功
- [ ] 600KB 文件 push/pull 哈希一致
- [ ] `logs\audit.jsonl` 有调用记录，含被拒记录
- [ ] 本地电脑无新增常驻进程与监听端口（工具执行完即退出）

## 7. 可选：链路太慢时自建 DERP 中继

若 `tailscale status` 显示中继绕远（如跨洲），可在自己的云服务器自建 DERP 中继，只服务自己的设备。部署步骤、证书与 derpMap 配置见姊妹仓库 [agent-magic-guide](https://github.com/Jasper916/agent-magic-guide) 的 DERP 章节。注意收益边界：云端 Agent 出口位置不在你掌控时，那段绕路中继治不了。
