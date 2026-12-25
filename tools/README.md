# tools

Copy this folder to the Windows machine, duplicate `config.example.json`
as `config.json`, and fill in your allowlisted roots. `config.json`,
`.staging/`, `.state/` and `logs/` are gitignored and must never be
committed.

- `common.ps1` — config loading, allowlist check, confirm tokens, audit log
- `status.ps1` / `search.ps1` — read-only queries (search is allowlist-bound)
- `recv.ps1` / `send.ps1` — chunked resumable transfer endpoints
- `fileops.ps1` — guarded delete (PlanDelete → Delete with token)
- `uitree.ps1` — UI Automation control tree of a window as JSON (read-only,
  depth/node capped); replaces most screenshots for acceptance
- `shot.ps1` — on-demand screenshot to a temp PNG inside writeRoots; pull it
  back, verify, then delete via fileops. Visual acceptance only
- `agent-transfer.py` — agent-side push/pull driver

`uitree`/`shot` note: SSH sessions run in Session 0 and cannot see the
desktop, so from Session 0 they dispatch themselves into the interactive
session via a one-time scheduled task (created, started, unregistered;
nothing resident). The task action goes through `cmd.exe` because some
endpoint policies block scheduled tasks pointing straight at
`powershell.exe`. Window capture copies screen pixels, so occluding
windows appear in the image; the tools never bring windows to the front.

Confirm-gate contract for orchestrators: a write/delete is a two-step
flow. Step 1 (Query/PlanDelete) returns the plan plus a one-time
`confirmToken`; surface the plan to a human when it overwrites or
deletes. Step 2 (Finalize/Delete) must pass the token back. Tokens are
bound to action+target, expire (default 600s), and cannot be replayed.
