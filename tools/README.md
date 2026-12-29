# tools

> Language note: this file and the code comments are in English; the
> main documentation (top-level README, docs/setup.md) is in Chinese.
> 本文件与代码注释为英文，主文档（顶层 README、docs/setup.md）为中文。

Copy this folder to the Windows machine, duplicate `config.example.json`
as `config.json`, and fill in your allowlisted roots. `config.json`,
`.staging/`, `.state/` and `logs/` are gitignored and must never be
committed.

- `common.ps1` — config loading, allowlist check, confirm tokens, audit log
- `status.ps1` / `search.ps1` — read-only queries (search is allowlist-bound)
- `recv.ps1` / `send.ps1` — chunked resumable transfer endpoints
- `fileops.ps1` — guarded delete (PlanDelete → Delete with token)
- `grant.ps1` — quota grants (PlanGrant → IssueGrant/Revoke/List);
  config `grantMode`: off (default) | required (write/delete need a
  valid grant: allowlist-subset scope + expiry + max uses, hashed
  ledger, atomic count). Mistake-proofing/quota discipline only
- `approval.ps1` — out-of-band approval popup inner tool (dispatched;
  `TestPopup` = one labelled test popup: dispatched auto-closing from
  Session 0, shown directly when run manually on the desktop;
  `TestPopupDirect` forces the direct clickable test popup, verifying
  the popup itself, not the dispatch channel). Config
  `approvalMode`: off (default) | shadow (audit would-prompt) |
  required (delete/overwrite need popup approval; timeout = refuse,
  receipt carries `wechatNotify` for the orchestrator to alert via
  WeChat - approval never happens in WeChat). Mistake-proofing only,
  same Windows user as the execution channel, not a security boundary
- `uitree.ps1` — UI Automation control tree of a window as JSON (read-only,
  depth/node capped); replaces most screenshots for acceptance.
  Sensitive read: arbitrary windows, not bounded by readRoots
- `shot.ps1` — on-demand screenshot to a NEW temp PNG inside writeRoots
  (default: first writeRoot's `.agent-bridge-tmp\`; an existing explicit
  `-OutPath` is refused, never overwritten); pull it back, verify, then
  delete via fileops. Visual acceptance only. Sensitive read: real
  screen pixels, not bounded by readRoots
- `agent-transfer.py` — agent-side push/pull driver (same version as the
  tool layer). Push refuses to overwrite without `--yes-overwrite`;
  `--grant-token` carries a grant when `grantMode=required`;
  `--no-compress` / `--no-mux` disable gzip payload compression /
  SSH connection reuse; batch scp is 16 chunks per group, one
  attempt, then immediate per-chunk fallback (push re-queries
  landed chunks first). `--max-chunks N` is a test hook (transfer
  at most N chunks, skip finalize, to simulate interruption)

`uitree`/`shot` note: SSH sessions run in Session 0 and cannot see the
desktop, so from Session 0 they dispatch themselves into the interactive
session via a one-time scheduled task (created, started, then stopped
and unregistered; nothing resident; 60s timeout). Arguments travel in a
JSON file under `.state/` and the task action is
`powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<script>"
-Inner -ArgsFile "<args file>"`, where both paths are tool-controlled
and quoted, so window titles / process names containing quotes, `&`,
`%` or spaces cannot break out into a command line (caller data never
enters the command line at all). The hidden `-ResultPath`/`-ArgsFile`
parameters are confined to tool-owned names directly inside
`.state/` (`<tool>-<32hex>.json` / `dispatch-<32hex>.json`); ledger
names (grants/confirm-tokens/approvals) are refused so an inner
result write cannot clobber state. Staging (`.staging/` root, the
`<id>` dir, chunk/meta/payload entries) must not contain
symlinks/junctions: recv/send refuse with `staging_link`, and
cleanup deletes links link-only without recursing through them.
Invalid `grantMode`/`approvalMode`/`evidenceMode` config values
fail safe (off/off/on) but are never silent: stderr
`config_warning` plus `configWarnings` in recv/fileops/status
receipts. On dispatch timeout the inner run
may still finish late and leave a result file in `.state/` or a
screenshot at the target path - check and clean up. Window capture
copies screen pixels, so occluding windows appear in the image; the
tools never bring windows to the front.

Confirm-gate contract for orchestrators: landing writes and deletes are
a two-step flow. Step 1 (Query/PlanDelete) returns the plan plus a
one-time `confirmToken`; step 2 (Finalize/Delete) must pass the token
back. Tokens are bound to action+target+plan digest (write: size +
content hash + overwrite flag; delete: size + mtime), expire (default
600s), and cannot be replayed after use. Caveats: re-planning does not
revoke earlier tokens (still usable until expiry while the digest
matches); tokens are stored in plaintext in `.state/`; the token-store
file lock fails closed (after ~5s waiting, minting throws and consuming
is refused rather than proceeding unlocked).
If the target changes after step 1, the token no longer matches and you
must re-plan. The token proves the calling PROGRAM saw the plan, not
that a human approved it: surface overwrite/delete plans to a human
before step 2 (`agent-transfer.py` enforces this for push overwrite
via `--yes-overwrite`; pull overwriting a local file has no such pause
- confirm with a human first). Exceptions, declared: staging
writes/cleanup and shot's new-file-only PNG do not go through the gate
(see [docs/setup.md](../docs/setup.md)).

Full parameter signatures for every tool are in the
[top-level README tool list](../README.md#工具清单);
`agent-transfer.py --help` documents the driver. SelfTest exits nonzero
when `ok:false`. It only proves a script loads and its allowlist/path
logic checks pass - it does not validate config, desktop dispatch, or
transfer. Requires Windows PowerShell 5.1 (powershell.exe); pwsh 7 is
untested. Roots in config.json must be non-empty arrays of absolute
paths. Staging holds full file copies on both sides (`.staging/<sha>/`
here, `.staging/push-<sha>/` / `.staging/pull-<sha>/` next to the
driver); successful transfers clean up, abandoned ones leave copies to
delete manually, and the receiving side needs roughly 2x the file size
of free space at assembly peak. Upgrade/rollback procedure:
[docs/setup.md section 8](../docs/setup.md#8-升级与回滚).

Scope honesty: this layer is orchestration discipline / mistake-proofing,
not a security boundary - whoever holds the SSH key equals that Windows
user and can bypass allowlists, gates and audit. Audit is best effort:
main calls are logged (including refusals, with the inner result for
dispatched uitree/shot; rotation is size-triggered and capped by
retention days plus at most 5 rotated copies), SelfTest is not, and an audit write failure
goes to stderr instead of failing silently or breaking the call.
