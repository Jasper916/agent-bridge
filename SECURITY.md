# Security Policy

## Scope honesty first

agent-bridge's tool layer is **orchestration discipline / mistake-proofing,
not a security boundary**. Whoever holds the SSH key equals that Windows
user and can bypass the allowlists, confirm gates, and audit log entirely
(see [README "安全模型 / security model"](README.md#安全模型威胁模型先说清)).
Reports of the form "a key holder
can run arbitrary commands" describe the documented design, not a
vulnerability. The roadmap item that would change this is an sshd
`ForceCommand` fixed dispatcher.

In scope for security reports:

- Bypasses of the tool-layer checks *by a caller who only uses the tools*
  (path traversal out of the allowlists, confirm-token replay/forgery,
  argument injection into the interactive-session dispatch, staging
  cleanup deleting outside `.staging/`).
- Sensitive-read tools (uitree/shot/search/status) returning more than
  documented, or writing outside their documented locations.
- The transfer driver (`agent-transfer.py`) trusting remote-supplied
  values into local paths, or overwriting local files without verification.
- Anything in this repository leaking real credentials, keys, or personal
  data.

## Supported versions

Only the latest release is supported. This is a v0.x personal project;
fixes land on the main branch and in the next release, not as backports.

## Reporting

Please report privately via GitHub Security Advisories ("Report a
vulnerability" on the repository's Security tab) rather than a public
issue. Include the tool, version (`version` field of its JSON output),
and a minimal reproduction. Expect an acknowledgement within 7 days;
this is a spare-time project, so fix timelines are best-effort and will
be stated honestly in the advisory thread.
