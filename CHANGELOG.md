# Changelog

仓库版本与工具层内部版本的对应关系见 [README「版本对应」](README.md#版本对应)。

## v0.4.0 / 工具层 2.2.0

阶段1：传输小批（连接复用/压缩/增量）+ 安全大批四步（grant 限额令牌、减调用、Git 证据、带外审批）。grant 与带外审批默认 off（影子验证通过后由使用者单独决定开启），诚实口径不变：防误操作与配额纪律，非安全边界。

- 带外审批（安全大批第 4 步，诚实降级：防误操作非安全边界，真隔离
  留阶段2）：config 新增 approvalMode（off 默认行为不变 / shadow 只记
  审计 would-prompt / required 时删除与覆盖写须桌面弹窗批准，拒绝为
  默认焦点、批准 1 秒内不可点、超时/派发失败默认拒绝）与
  approvalTimeoutSec（默认 60）。批准绑定 action+target+计划摘要哈希，
  执行前复验防 TOCTOU；人拒绝同计划 120 秒冷却禁止自动重弹；超时/
  不可用回执带 wechatNotify 标记由编排层微信提醒（不在微信批准）。
  结果码 approval_denied/approval_timeout/approval_unavailable/
  approval_denied_cooldown；白名单外维持硬拒绝不进带外；审计不可关。
  新工具 approval.ps1（弹窗内层 + TestPopup 自动关闭测试弹窗）。
  TestPopup 在交互桌面手动运行时改为直弹（原经计划任务派发，终端
  策略拦截任务创建时会 dispatch_timeout 无弹窗），新增
  TestPopupDirect 强制直跑（批准/拒绝可点、30 秒自动超时，只验
  弹窗本体不验派发链路）；Session 0 派发与正式 required 逻辑不变。
  弹窗界面全简体中文（标题/正文/批准/拒绝按钮/超时说明，含删除与
  覆盖摘要）；approval/fileops/recv 三文件改 UTF-8 BOM 编码保
  PowerShell 5.1 解码不乱码，正式逻辑不变。
  回滚：代码拷回旧版即恢复；.state/approvals.json 残留无害。

- Git 证据（安全大批第 3 步）：recv Finalize / fileops Delete 回执附
  `evidence`——目标在 Git 仓库内时由 Git 本身采集 repo 相对路径、
  HEAD、目标 porcelain 状态、diff --stat、变更文件清单（上限 50）与
  工作区干净状态，不认调用方自报。采集永不阻塞写操作：非仓库/
  git 缺失/超时/无 HEAD 诚实降级（status=not_repo/degraded/disabled
  + reason 原因码）。脱敏：相对路径、diff 正文默认关
  （evidenceDiffMaxChars=0，可限长开启且密钥样行脱敏）；git 固定
  参数数组无 shell、--no-pager/--no-optional-locks、fsmonitor/hooks/
  external-diff/textconv 中和、整体超时杀进程（evidenceTimeoutSec
  默认 5）。config 新增 evidenceMode（on 默认/off）。

- 减调用（安全大批第 2 步）：分块传输改批量 scp（每组 16 块一次
  调用、只尝试一次，失败立即回退逐块，见下方推送前审查修复；
  逐块哈希验与整文件验不变）；push 合并两次 Query 为
  一次（chunk hashes 先落 staging 根固定名
  `chunk-hashes-<id>-<payloadSha>-<随机>.txt`，单次 Query 返回
  overwrite/existing/confirmToken，recv 只认两个固定名且拒链接文件；
  旧 recv 或 staging 根缺失自动回退两段 Query）。校验点不减：
  白名单、参数、哈希格式/计数、令牌绑定、grant、审计全保留；
  覆盖人工门仍在发块之前。300KB 真机：push 远程调用 7→4、
  pull 5→3（耗时受路径状态影响大，见实测记录）。

- grant 限额令牌（安全大批第 1 步）：外层配额（白名单子集范围 +
  有效期默认 1 小时 + 最大次数 + 审批模式每次/首次，无免审）与现有
  confirmToken 内层一次性确认组合，两者都验；发放走 confirmToken
  两步门（新工具 grant.ps1 PlanGrant/IssueGrant/Revoke/List）。
  账本只存令牌哈希，次数扣减锁内原子，并发不超额；范围校验解析
  符号链接/junction 后复检，白名单外维持硬拒绝，grant 不可达工具
  目录。config 新增 grantMode（off 默认 / required 时 write/delete
  无有效 grant 拒绝）；驱动新增 --grant-token。错误码 grant_required/
  grant_invalid/grant_expired/grant_exceeded/grant_out_of_scope/
  grant_busy，拒绝记审计（抑制只合并计数）。诚实口径：发放与使用
  同通道同用户，属防误操作与配额纪律，非安全边界。
- 回滚：代码拷回旧版即恢复旧行为；.state/grants.json 残留无害
  （旧代码不读），已发 grant 随代码回滚失效、需重新发放；已消费
  次数与已执行动作不可逆。

- 连接复用：驱动 ssh/scp 默认 ControlMaster=auto + ControlPersist=120
  热连接（控制套接字在私有临时目录 0700、%C 哈希命名），小文件不再
  逐调用付 SSH 握手；mux 失败自动回退普通连接不阻塞传输，
  `--no-mux` / `AGENT_BRIDGE_NO_MUX` 可关。
- 压缩：≥64KB 且采样压缩率 <90%（已压缩扩展名跳过）时 gzip 后分块，
  接收端精确大小上限解压（防压缩炸弹）并验原文件哈希；不可压缩跳过。
  协议只在压缩时多传 `-Encoding/-OrigSize/-OrigSha256`（push）与
  `-Compress`（pull），旧端不识别会明确报错，驱动自动降级不压缩重试；
  不压缩时与旧协议逐字一致。
- 增量：目标已存在同哈希文件整文件跳过（push 经 recv Query 回报
  destSha256、pull 经 send 新增 Hash 模式预查），回执注明 skippedBytes；
  块级续传跳过量也计入 skippedBytes。
- 真机验证（作者机器）：grant 影子验证三类拒绝、减调用 push/pull
  往返哈希、Git 证据五态与 git 缺失/超时降级、中文弹窗本体点击
  均实测；交互会话派发通道在作者机器被终端策略间歇拦截（计划任务
  创建失败）时 uitree/shot/required 弹窗 fail-closed，派发链路挂牌
  跟踪，阶段2常驻托盘代理根治。
- 推送前审查修复（同版本内，P0/P1）：CI 版本一致性检查更新到
  v2.2.0（工具头/驱动/CHANGELOG 标题行，旧版 v2.1.3 残留检查保留
  查 tools/）；泄漏扫描正则修复单反斜杠，真实个人用户目录路径
  能命中（原四重反斜杠永不匹配）。staging 链接防护：recv
  Query/Finalize、send Split/Cleanup 检查 `.staging` 根、`<id>`
  目录及内部 chunk/meta/payload/chunk-hashes 是否为
  symlink/junction，链接即 `staging_link` 拒绝；清理走
  Remove-StagingTree（链接只删链接本身、递归删前复检、仍有链接
  拒绝递归并在回执标 `stagingCleaned=false`）。ResultPath/ArgsFile
  限定工具自有命名（`<tool>-<32hex>.json` /
  `dispatch-<32hex>.json`，直属 `.state/`），grants/
  confirm-tokens/approvals 等账本名拒绝，Write-ResultJson 内层
  再验一次。配置非法 grantMode/approvalMode/evidenceMode 不再
  静默：fail-safe 回退（off/off/on）+ stderr `config_warning` +
  recv/fileops/status 回执 `configWarnings`，驱动转告远端警告。
  驱动 gzip 降级递归传 grant_token（原降级后 grant 丢失）。
  Git 证据：porcelain 改 `--untracked-files=all`（未跟踪子目录
  逐文件列）、check-ignore 识别被忽略目标（`targetIgnored`/
  `fileStatus=ignored`，不再假 clean）、diff/diff-stat 失败降级
  `diff_failed` 不报 complete、256KB 输出截断标
  changedTruncated、路径用 literal pathspec。批量 scp 改每组
  16 块只尝试一次、失败立即回退逐块（不再整组重试放大慢链路
  浪费；push 回退前重查已落地块跳过并刷新令牌）。docs/setup
  更新九工具 SelfTest 清单、升级 scp 清单补 grant/approval、
  config 新字段与非法值警告、2.2.0 混版口径；README 工具签名
  补 recv/send/fileops/grant/transfer 新参数。
- 已知限制挂牌（逐项，未修/未验明说）：① 本批 PowerShell 改动
  未在真机/pwsh 实跑（审查机无 pwsh），靠 CI Windows PS 5.1
  解析+九工具 SelfTest 与真机 staging 链接/弹窗/派发复验，
  推送后 CI 红或真机异常须回滚本批；② staging 链接防护是
  检查时点防护，驱动 scp 发块在 Query 检查之后，同用户进程
  检查后预埋同名块链接仍可让 scp 写穿（Finalize 拒绝读/清理，
  但写穿已发生），根治需 ForceCommand+禁 scp 直达（阶段2）；
  ③ ResultPath 命名限定防账本误写，不防同用户伪造合规命名
  结果文件（诚实口径不变，真隔离阶段2）；④ Git 证据对含引号/
  换行文件名的 porcelain 引号路径匹配可能漏报 fileStatus，
  未跟踪/被忽略目标 diff 为空靠 porcelain/check-ignore 判定；
  ⑤ 批量 scp 组大小固定 16 块/超时 600 秒，未做吞吐自适应，
  极慢链路（约 <3.5KB/s）整组可能超时一次后回退逐块（有界，
  不放大）；⑥ configWarnings 只进 recv/fileops/status 回执，
  其余工具只有 stderr，数值字段钳制仍不警告；⑦ 2.1.3↔2.2.0
  混版降级路径为逻辑审查、未真机混版验收；⑧ staging 内只读
  文件可让递归清理失败（`stagingCleaned=false`/Cleanup 报错，
  需手动删）；⑨ grant/approval 默认 off，影子验证与切
  required 由使用者单独决定（不变）。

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
