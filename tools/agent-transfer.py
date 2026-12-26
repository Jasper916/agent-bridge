#!/usr/bin/env python3
"""agent-bridge transfer v2.1.3 - chunked resumable push/pull over SSH.

Requires Python 3.8+ and OpenSSH ssh/scp on PATH. ssh runs with
BatchMode (no password/host-key prompts: pre-trust the host key and use
key auth) and a connect timeout, so a dead link fails instead of hanging
on a prompt. The remote side needs Windows PowerShell 5.1
(powershell.exe), not pwsh 7.

Runs on the agent side. Chunks move as files via scp (binary stdin
streaming proved unreliable on slow relay links); Query/Finalize control
calls go over ssh and return JSON. Every chunk carries its own SHA256:
a corrupted chunk is detected and re-sent alone, and re-running the same
command resumes by transferring only missing/invalid chunks.

Write gate: push first runs recv Query (the plan step), which validates
the destination against the remote allowlist and returns a one-time
confirm token. Finalize must echo that token back, so a write can never
happen without the plan having been seen BY THIS PROGRAM. The token does
not prove a human approved anything. If the plan would overwrite an
existing file, push stops before sending any chunk unless
--yes-overwrite is passed; only pass it after a human confirmed the
overwrite. This whole layer is orchestration discipline, not a security
boundary: whoever holds the SSH key can bypass it (see README).

Remote command construction: paths are never spliced into a double-quoted
PowerShell string (where $(...) would execute). The remote script is
built with single-quoted literals ('' escapes a quote; $, `, ", ; are
inert inside) and sent as -EncodedCommand base64, so neither the remote
shell nor PowerShell re-parses caller data.

Configuration (flags override env):
  --host        SSH host alias          (env AGENT_BRIDGE_HOST)
  --remote-dir  tools dir on Windows    (env AGENT_BRIDGE_REMOTE_DIR)
  --ssh-config  ssh config path         (env AGENT_BRIDGE_SSH_CONFIG)

Usage:
  agent-transfer.py push <local_file> <remote_dest_path> [--yes-overwrite]
  agent-transfer.py pull <remote_path> <local_dest>
"""
import argparse, base64, hashlib, json, os, re, secrets, subprocess, sys, time

VERSION = "2.1.3"
CHUNK = 131072  # 128KB: larger chunks get cut by slow relay links (measured)
STAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".staging")
SHA_RE = re.compile(r"^[0-9a-f]{64}\Z")
# Host is passed as an ssh/scp argv element: a value starting with '-'
# (e.g. -oProxyCommand=...) would be parsed as an ssh OPTION and could run
# a local command on the agent side. Only allow alias/hostname/user@host
# shapes, never a leading dash.
HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@-]*\Z")
# Remote paths must be absolute Windows paths; a relative path would be
# resolved against the sshd session's working directory, which is not a
# stable or documented place.
WIN_ABS_RE = re.compile(r"^([A-Za-z]:[\\/]|\\\\)")
# Refresh the confirm token when a slow transfer approaches the default
# 600s TTL (config confirmTokenTtlSec on the Windows side; if you set it
# below ~10 minutes, large pushes may still expire - re-running resumes).
TOKEN_REFRESH_AFTER_SEC = 480
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4"]


def require_windows_abs(path, what):
    if not WIN_ABS_RE.match(path or ""):
        raise ValueError(f"{what} must be an absolute Windows path "
                         f"(e.g. C:\\AgentBridge\\workspace\\file.zip), got: {path!r}")


def check_remote_version(q):
    v = q.get("version")
    if v and v != VERSION:
        print(f"warning: remote tool version {v} != driver {VERSION}; "
              f"update both sides together", file=sys.stderr, flush=True)


class Bridge:
    def __init__(self, host, remote_dir, ssh_config=None):
        if not HOST_RE.match(host or ""):
            raise ValueError(f"invalid --host {host!r}: use an ssh config alias "
                             f"or hostname (no leading '-', no spaces/options)")
        require_windows_abs(remote_dir, "--remote-dir")
        self.host = host
        self.remote_dir = remote_dir.rstrip("\\/")
        self.ssh = ["ssh", "-T"] + SSH_OPTS
        self.scp = ["scp"] + SSH_OPTS
        if ssh_config:
            self.ssh += ["-F", ssh_config]
            self.scp += ["-F", ssh_config]
        self.ssh.append(host)

    @staticmethod
    def ps_quote(value):
        """PowerShell single-quoted literal for a string value."""
        return "'" + str(value).replace("'", "''") + "'"

    def ps(self, script, *pairs):
        """Remote command invoking a tool script with (flag, value) pairs.

        String values become single-quoted literals, ints stay bare.
        The whole script travels as -EncodedCommand base64 (UTF-16LE),
        whose alphabet has no spaces/quotes/&/%/$ for any shell layer to
        split, expand or execute.
        """
        parts = ["&", self.ps_quote(f"{self.remote_dir}\\{script}")]
        for flag, value in pairs:
            parts.append(flag)
            if isinstance(value, int):
                parts.append(str(value))
            elif value is not None:
                parts.append(self.ps_quote(value))
        script_text = " ".join(parts)
        encoded = base64.b64encode(script_text.encode("utf-16-le")).decode("ascii")
        return ("powershell -NoProfile -ExecutionPolicy Bypass "
                f"-EncodedCommand {encoded}")

    def run_json(self, cmd, timeout=300):
        try:
            p = subprocess.run(self.ssh + [cmd], capture_output=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"remote call timed out after {timeout}s "
                               f"(link down, or remote tool hung)")
        err = p.stderr.decode("utf-8", "replace")
        if "audit_failed" in err:
            # The tool call may still succeed, but its audit record did
            # not land; surface that instead of swallowing stderr.
            print(f"warning: remote audit log write failed: {err.strip()[:300]}",
                  file=sys.stderr, flush=True)
        out = p.stdout.decode("utf-8", "replace").strip()
        if not out:
            raise RuntimeError(f"empty remote reply rc={p.returncode}: "
                               f"{p.stderr.decode('utf-8', 'replace')[:500]}")
        try:
            result = json.loads(out.splitlines()[-1])
        except json.JSONDecodeError:
            raise RuntimeError(f"remote reply is not JSON rc={p.returncode}: {out[:500]}")
        if not isinstance(result, dict):
            raise RuntimeError(f"remote reply is not a JSON object: {out[:500]}")
        if p.returncode != 0 or result.get("ok") is False:
            raise RuntimeError(f"remote refused: {json.dumps(result, ensure_ascii=False)}")
        return result

    def scp_file(self, src, dst, timeout=600, retries=8):
        # Local source paths starting with '-' would be read as scp options;
        # our staging paths are absolute, and remote specs start with host:.
        last_err = ""
        for attempt in range(1, retries + 1):
            try:
                p = subprocess.run(self.scp + [src, dst], capture_output=True,
                                   timeout=timeout)
                if p.returncode == 0:
                    return
                last_err = (f"rc={p.returncode}: "
                            f"{p.stderr.decode('utf-8', 'replace')[:500]}")
            except subprocess.TimeoutExpired:
                last_err = f"timed out after {timeout}s"
            if attempt < retries:
                print(f"  scp attempt {attempt} failed ({last_err}), retrying",
                      flush=True)
                time.sleep(8)
        raise RuntimeError(f"scp failed after {retries} attempts: {last_err}")

    def remote_scp_path(self, win_path):
        return f"{self.host}:" + win_path.replace("\\", "/")


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def ensure_stage(stage):
    # A pre-planted symlink at the staging dir (or its parent) would
    # redirect chunk writes/scp targets outside staging. Refuse it;
    # a real staging dir from an earlier interrupted run is fine.
    if os.path.islink(STAGE) or os.path.islink(stage):
        raise RuntimeError(f"staging path is a symlink, refusing: {stage}")
    os.makedirs(stage, exist_ok=True)
    if os.path.islink(stage):
        raise RuntimeError(f"staging path is a symlink, refusing: {stage}")


def unlink_if_symlink(path):
    # open('wb') and scp both follow symlinks: a planted link at a
    # chunk/hashes path would overwrite its target with chunk content.
    if os.path.islink(path):
        os.remove(path)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def push(bridge, local, dest, max_chunks=None, yes_overwrite=False):
    require_windows_abs(dest, "push destination")
    if not os.path.isfile(local):
        raise ValueError(f"local source is not a file: {local}")
    size = os.path.getsize(local)
    sha = sha256_file(local)
    n = (size + CHUNK - 1) // CHUNK if size else 0
    with open(local, "rb") as f:
        chunk_hashes = [sha256_bytes(f.read(CHUNK)) for _ in range(n)]
    if os.path.getsize(local) != size:
        raise RuntimeError("local file changed size while hashing; re-run")

    def query(with_hashes_file):
        # Chunk hashes travel as a staging FILE, not on the command line:
        # inline, -EncodedCommand expansion hits the Windows ~32K command
        # line limit at roughly 24MB of payload.
        pairs = [("-Mode", "Query"), ("-Id", sha), ("-Dest", dest),
                 ("-Size", size), ("-ChunkSize", CHUNK), ("-Sha256", sha)]
        if with_hashes_file:
            pairs.append(("-ChunkHashesFile", "chunk-hashes.txt"))
        return bridge.run_json(bridge.ps("recv.ps1", *pairs))

    # Plan step 1 (no hashes yet): creates staging, reports overwrite.
    # The confirm token only proves this program saw the plan. A human
    # must approve overwriting; stop before sending anything.
    # Re-running with --yes-overwrite resumes from existing chunks.
    q = query(False)
    check_remote_version(q)
    if q.get("overwrite") and not yes_overwrite:
        raise SystemExit(
            f"overwrite needs human confirmation: {dest} already exists "
            f"(size={size}). Confirm with a human, then re-run with "
            f"--yes-overwrite.")
    stage = os.path.join(STAGE, "push-" + sha)
    ensure_stage(stage)
    if n:
        hashes_path = os.path.join(stage, "chunk-hashes.txt")
        unlink_if_symlink(hashes_path)
        with open(hashes_path, "w", encoding="ascii", newline="\n") as f:
            f.write("\n".join(chunk_hashes) + "\n")
        bridge.scp_file(hashes_path, bridge.remote_scp_path(
            f"{bridge.remote_dir}\\.staging\\{sha}\\chunk-hashes.txt"))
        # Plan step 2: hash-verified existing-chunk report + fresh token.
        q = query(True)
    token = q.get("confirmToken")
    if not token:
        raise RuntimeError(f"remote Query returned no confirmToken: {q}")
    token_at = time.time()
    existing = {i for i in q.get("existing", [])
                if isinstance(i, int) and 0 <= i < n}
    missing = [i for i in range(n) if i not in existing]
    print(f"push {local} -> {dest}: size={size} chunks={n} existing={len(existing)} "
          f"missing={len(missing)} overwrite={q.get('overwrite')}", flush=True)
    if max_chunks is not None:
        missing = missing[:max_chunks]
        print(f"(simulated interrupt: sending only first {len(missing)} missing chunks)", flush=True)
    sent_bytes = 0
    t0 = time.time()
    with open(local, "rb") as f:
        for i in missing:
            f.seek(i * CHUNK)
            data = f.read(CHUNK)
            cpath = os.path.join(stage, f"chunk-{i:06d}")
            unlink_if_symlink(cpath)
            with open(cpath, "wb") as cf:
                cf.write(data)
            bridge.scp_file(cpath, bridge.remote_scp_path(
                f"{bridge.remote_dir}\\.staging\\{sha}\\chunk-{i:06d}"))
            os.remove(cpath)
            sent_bytes += len(data)
            print(f"  chunk {i} sent ({len(data)} bytes)", flush=True)
    elapsed = time.time() - t0
    rate = round(sent_bytes / elapsed / 1024, 1) if elapsed and sent_bytes else None
    result = {"tool": "transfer", "version": VERSION, "op": "push", "size": size,
              "sha256": sha, "chunks": n, "sentChunks": len(missing),
              "sentBytes": sent_bytes, "elapsedSec": round(elapsed, 1),
              "kbPerSec": rate, "kbps": rate}  # kbps kept as legacy alias (it is KiB/s)
    if max_chunks is None:
        if time.time() - token_at > TOKEN_REFRESH_AFTER_SEC:
            # Slow link: the plan token may expire before Finalize.
            # Re-plan (hashes file is still in staging) for a fresh token.
            # If the destination appeared meanwhile and no human approved
            # overwriting it, stop instead of clobbering it.
            q = query(bool(n))
            if q.get("overwrite") and not yes_overwrite:
                raise SystemExit(
                    f"overwrite needs human confirmation: {dest} appeared "
                    f"during transfer. Confirm with a human, then re-run "
                    f"with --yes-overwrite (chunks resume).")
            token = q.get("confirmToken") or token
        fin = bridge.run_json(bridge.ps("recv.ps1", ("-Mode", "Finalize"),
                                        ("-Id", sha), ("-ConfirmToken", token)))
        result["finalize"] = fin
        if fin.get("sha256") != sha:
            raise RuntimeError(f"finalize verify failed: {fin}")
        for name in os.listdir(stage):
            os.remove(os.path.join(stage, name))
        os.rmdir(stage)
    print(json.dumps(result, ensure_ascii=False))
    return result


def pull(bridge, remote, dest, max_chunks=None):
    require_windows_abs(remote, "pull source")
    if os.path.isdir(dest):
        raise ValueError(f"local destination is a directory: {dest}")
    q = bridge.run_json(bridge.ps("send.ps1", ("-Mode", "Split"),
                                  ("-Path", remote), ("-ChunkSize", CHUNK)))
    check_remote_version(q)
    sha, size, n = q.get("sha256"), q.get("size"), q.get("chunks")
    chunk_hashes = q.get("chunkHashes") or []
    # Everything below is remote-supplied and becomes local paths / loop
    # bounds / deletion targets. Validate before trusting any of it: a
    # sha like ../../x must never reach the staging path computation.
    if not SHA_RE.match(sha or ""):
        raise RuntimeError(f"remote returned invalid sha256: {sha!r}")
    if not isinstance(size, int) or size < 0 or not isinstance(n, int) or n < 0:
        raise RuntimeError(f"remote returned invalid size/chunks: {size!r}/{n!r}")
    if n != ((size + CHUNK - 1) // CHUNK if size else 0):
        raise RuntimeError(f"remote chunks={n} inconsistent with size={size}")
    if len(chunk_hashes) != n or not all(SHA_RE.match(h or "") for h in chunk_hashes):
        raise RuntimeError("remote chunkHashes missing or malformed")
    if n > 999999:
        raise RuntimeError(f"remote chunks={n} exceeds the 999999 chunk cap")
    stage = os.path.join(STAGE, "pull-" + sha)
    ensure_stage(stage)

    def valid_local(i):
        cpath = os.path.join(stage, f"chunk-{i:06d}")
        if os.path.islink(cpath) or not os.path.exists(cpath):
            return False
        return sha256_file(cpath) == chunk_hashes[i]

    missing = [i for i in range(n) if not valid_local(i)]
    print(f"pull {remote} -> {dest}: size={size} chunks={n} missing={len(missing)}", flush=True)
    if max_chunks is not None:
        missing = missing[:max_chunks]
        print(f"(simulated interrupt: fetching only first {len(missing)} missing chunks)", flush=True)
    got_bytes = 0
    t0 = time.time()
    for i in missing:
        cpath = os.path.join(stage, f"chunk-{i:06d}")
        for attempt in range(1, 4):
            unlink_if_symlink(cpath)
            bridge.scp_file(bridge.remote_scp_path(
                f"{bridge.remote_dir}\\.staging\\{sha}\\chunk-{i:06d}"), cpath)
            if valid_local(i):
                break
            print(f"  chunk {i} hash mismatch, re-fetching (attempt {attempt})", flush=True)
        else:
            raise RuntimeError(f"chunk {i} still corrupt after re-fetch")
        got_bytes += os.path.getsize(cpath)
        print(f"  chunk {i} fetched", flush=True)
    elapsed = time.time() - t0
    rate = round(got_bytes / elapsed / 1024, 1) if elapsed and got_bytes else None
    result = {"tool": "transfer", "version": VERSION, "op": "pull", "size": size,
              "sha256": sha, "chunks": n, "fetchedChunks": len(missing),
              "fetchedBytes": got_bytes, "elapsedSec": round(elapsed, 1),
              "kbPerSec": rate, "kbps": rate}  # kbps kept as legacy alias (it is KiB/s)
    if max_chunks is None:
        # Assemble to a temp file in the destination directory, verify,
        # then atomically replace. The old destination survives any
        # failure before the replace.
        dest_abs = os.path.abspath(dest)
        os.makedirs(os.path.dirname(dest_abs), exist_ok=True)
        # Random name + O_EXCL: a predictable tmp name lets a planted
        # symlink redirect the assembly write onto an arbitrary local
        # file (open('wb') follows links). O_EXCL refuses any existing
        # path, symlink or not.
        tmp_dest = None
        fd = None
        for _ in range(10):
            candidate = dest_abs + ".bridge-tmp-" + secrets.token_hex(8)
            try:
                fd = os.open(candidate, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o666)
                tmp_dest = candidate
                break
            except FileExistsError:
                continue
        if fd is None:
            raise RuntimeError("could not create a unique temp file next to destination")
        try:
            with os.fdopen(fd, "wb") as out:
                for i in range(n):
                    with open(os.path.join(stage, f"chunk-{i:06d}"), "rb") as f:
                        out.write(f.read())
            actual = sha256_file(tmp_dest)
            result["verified"] = (actual == sha)
            if actual != sha:
                raise RuntimeError(f"pull sha256 mismatch: {actual} != {sha} "
                                   f"(existing destination left untouched)")
            os.replace(tmp_dest, dest_abs)
        except BaseException:
            try:
                os.remove(tmp_dest)
            except OSError:
                pass
            raise
        for f in os.listdir(stage):
            os.remove(os.path.join(stage, f))
        os.rmdir(stage)
        try:
            bridge.run_json(bridge.ps("send.ps1", ("-Mode", "Cleanup"), ("-Id", sha)))
        except RuntimeError as e:
            # The file is already verified and in place; a failed remote
            # staging cleanup must not report the pull as failed.
            print(f"warning: remote staging cleanup failed ({e}); "
                  f"staging copy remains on the Windows side until Cleanup",
                  file=sys.stderr, flush=True)
    print(json.dumps(result, ensure_ascii=False))
    return result


if __name__ == "__main__":
    ap = argparse.ArgumentParser(
        description="Chunked resumable push/pull between the agent side and "
                    "a Windows machine running the agent-bridge tools. "
                    "Progress lines go to stdout; the final line is a JSON "
                    "result. Push refuses to overwrite without "
                    "--yes-overwrite (human confirmation).",
        epilog="examples:\n"
               "  agent-transfer.py push ./file.zip 'C:\\AgentBridge\\workspace\\file.zip'\n"
               "  agent-transfer.py pull 'C:\\AgentBridge\\workspace\\out.zip' ./out.zip\n"
               "config via --host/--remote-dir/--ssh-config or env "
               "AGENT_BRIDGE_HOST / AGENT_BRIDGE_REMOTE_DIR / AGENT_BRIDGE_SSH_CONFIG",
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["push", "pull"])
    ap.add_argument("src", help="push: local file; pull: absolute Windows path")
    ap.add_argument("dst", help="push: absolute Windows path; pull: local file")
    ap.add_argument("--host", default=os.environ.get("AGENT_BRIDGE_HOST"),
                    help="ssh config alias or hostname (env AGENT_BRIDGE_HOST)")
    ap.add_argument("--remote-dir", default=os.environ.get("AGENT_BRIDGE_REMOTE_DIR"),
                    help="tools dir on Windows (env AGENT_BRIDGE_REMOTE_DIR)")
    ap.add_argument("--ssh-config", default=os.environ.get("AGENT_BRIDGE_SSH_CONFIG"),
                    help="ssh config path (env AGENT_BRIDGE_SSH_CONFIG)")
    ap.add_argument("--max-chunks", type=int, default=None,
                    help="test hook: transfer at most N chunks, skip finalize")
    ap.add_argument("--yes-overwrite", action="store_true",
                    help="push only: a human has confirmed overwriting "
                         "an existing destination file")
    a = ap.parse_args()
    if not a.host or not a.remote_dir:
        sys.exit("error: set --host/--remote-dir or AGENT_BRIDGE_HOST/AGENT_BRIDGE_REMOTE_DIR")
    if a.max_chunks is not None and a.max_chunks < 0:
        sys.exit("error: --max-chunks must be >= 0")
    if a.yes_overwrite and a.op != "push":
        sys.exit("error: --yes-overwrite only applies to push")
    try:
        bridge = Bridge(a.host, a.remote_dir, a.ssh_config)
        if a.op == "push":
            push(bridge, a.src, a.dst, a.max_chunks, yes_overwrite=a.yes_overwrite)
        else:
            pull(bridge, a.src, a.dst, a.max_chunks)
    except (RuntimeError, ValueError, OSError) as e:
        sys.exit(f"error: {e}")
