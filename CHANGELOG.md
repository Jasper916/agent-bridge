# Changelog

仓库版本与工具层内部版本的对应关系见 [README「版本对应」](README.md#版本对应)。

## v0.3.3 / 工具层 2.1.3

- 修复 uitree/shot 交互会话派发 `dispatch_timeout`：原派发经
  cmd.exe + `powershell -EncodedCommand`，在作者机器的交互会话计划
  任务里静默 exit 1（无 stderr、无结果文件；同一编码命令经 SSH
  可正常运行，疑似终端策略/杀软对计划任务发起的编码命令拦截）。
  改为任务动作直连 `powershell.exe -File "<script>" -Inner
  -ArgsFile "<args>"`：两条路径均为工具控制、加引号，调用方数据
  仍只走 .state 下的 JSON 参数文件，注入面不变。真机验证 shot
  全屏出图、uitree 不回归。
- 升级注意：从工具层 ≤2.1.1 升级时，新驱动给 recv 传旧版不认识
  的 `-ChunkHashesFile` 参数，非空文件 push 会失败（该参数是
  2.1.2 引入的；从 2.1.2 升 2.1.3 传输参数面未变，但混版未做
  真机验收，不要依赖混用）。云端驱动与电脑侧工具层同批升级。
  可执行顺序见 docs/setup.md 第 8 节：备份整目录后，用 scp 直传
  全部新版 `.ps1` 到电脑侧工具目录（不要用新驱动 push 工具文件
  ——工具目录通常不在 writeRoots 内，会被白名单拒绝；也不要为此
  把工具目录加进 writeRoots），`config.json`、`.state/`、
  `.staging/`、`logs/` 不覆盖；再换 Agent 侧驱动并逐项验收。
- README 实测表补家里 300M 宽带上午与晚高峰数据（WiFi+单线程
  下行口径、上行未测，网线复测待办），并修正数据口径与归因
  段落的日期归属。
- 发布前对抗审查修复（同版本内）：令牌库单条坏记录不再拖垮全部
  铸造/校验、令牌库原子写、锁超时改为失败关闭（防并行重放）；
  传输块数上限 999999 前置拒绝（超限原先传完也无法 Finalize）；
  七个工具未预期异常统一转 JSON `internal_error` + exit 1；
  uitree/shot 内层早退（配置缺失/参数非法）写结果文件，不再让
  外层白等 60 秒报误导性 `dispatch_timeout`；shot 落盘改
  CreateNew 真拒覆盖；驱动 pull 临时文件随机名 + O_EXCL、暂存
  路径符号链接拒绝/摘除（防预埋链接覆盖本地文件）；CI 版本
  一致性检查覆盖全部工具头与 README/CHANGELOG。

## v0.3.2 / 工具层 2.1.2

12 维审查（正确性/安全对抗/隐私/可复现/文档一致/易用/合规/工程化/
可维护/叙事/性能/失败模式）的修复版，新发现 P0/P1 与上一轮 P1 顺手修：

- 传输驱动：`--host` 选项注入封堵（`-oProxyCommand=` 类值拒绝）、
  pull 校验远端 sha/size/chunks/逐块哈希后才拼本地路径（防 `../../`
  穿越与任意删除）、pull 先写临时文件验哈希再原子替换（失败不毁原
  文件）、push 逐块哈希改走 staging 文件（解除约 24MB 命令行上限）、
  慢链路自动续签确认令牌、ssh BatchMode+连接超时、结构化错误与
  参数校验（相对 Windows 路径、负 `--max-chunks` 等直接报错）。
- 令牌：绑定计划摘要（写=size+哈希+overwrite，删=size+mtime），
  计划后换文件/目标出现消失即失效；令牌库加文件锁防并发丢失/重放。
- recv：参数与 meta 全校验、Id 必须等于内容哈希、dest 为目录拒绝、
  staging 异名文件不再崩、组装用唯一临时名（不再截断预存的
  `<dest>.bridge-tmp`）、验哈希后才消费令牌、无哈希时 existing 不再
  只验长度冒充有效。
- fileops 删除失败不再假报 ok；search 静默截断改为 `truncated` 标记
  且文本搜索扫全部文件、行文本封顶、含隐藏文件；status 补 UDP
  监听端口；uitree/shot 标题改纯子串匹配（通配符不再误匹配别的
  窗口）、shot 无选择器默认前台窗口（与 uitree 一致）、最小化窗口
  拒绝出黑图、失败退出码统一为 1、结果文件原子发布、派发超时先
  停任务再注销。
- 配置校验：roots 必须为绝对路径、数值项钳制；审计/令牌/meta 写
  无 BOM UTF-8，审计轮转防同秒覆盖；SelfTest 改为真实逻辑自检并
  明说不覆盖配置/桌面/传输。
- P2 顺手修 + SelfTest 退出码：七工具 SelfTest 改走统一出口，
  `ok:false` 时退出码非零（此前恒为 0），CI 同时校验 `ok` 与
  退出码；审计轮转补份数上限（最多保留 5 份）且清理只碰轮转
  后缀文件；姊妹仓 DERP 章节直链、术语首次出现对齐、快速开始
  链 setup 锚点、tools/README 语言并存注明。
- 结构件：新增 SECURITY.md、CHANGELOG.md、CI（Windows 解析全部
  .ps1 并跑 SelfTest + Python 编译/JSON/脱敏检查）、Issue 模板；
  .gitignore 补截图与凭据类模式。

## v0.3.1 / 工具层 2.1.1（未发布）

P0 修复版：安全表述诚实化（工具层是编排纪律不是安全边界、持钥者
等同该 Windows 用户、令牌只证明程序见过计划）、shot 默认路径落
writeRoot 临时目录且拒覆盖、recv Id 校验与派发/传输注入修复
（参数走 JSON 文件 + EncodedCommand、单引号字面量）、敏感读进
安全模型、审计补齐与尽力而为声明、push 覆盖需 `--yes-overwrite`、
版本与实测数据口径修正。

## v0.3.0 / 工具层 2.1.0

三期：uitree 控件树只读、shot 按需截图（白名单内临时文件）。

## 工具层 2.0.0（二期）

目录白名单、写/删确认门、审计日志、每块 SHA256、配置化。

## 工具层 1.1.0（一期）

status/search/分块续传。
