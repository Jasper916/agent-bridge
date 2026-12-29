#!/usr/bin/env python3
"""agent-bridge transfer v2.2.0 - chunked resumable push/pull over SSH.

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
import argparse, base64, gzip, hashlib, json, os, re, secrets, subprocess, sys, tempfile, time

VERSION = "2.2.0"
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
# Compression (stage-1 small batch, unreleased): gzip the payload before
# chunking when it clearly pays. Hashes that gate the transfer are the
# payload's; the ORIGINAL file hash/size travel alongside and are verified
# after decompression on the receiving side. Already-compressed formats
# skip by extension; everything else is decided by a sample ratio so we
# never burn CPU (or expand the payload) on incompressible data.
COMPRESS_MIN_SIZE = 65536
COMPRESS_SAMPLE = 262144
COMPRESS_MAX_RATIO = 0.90
INCOMPRESSIBLE_EXTS = {
    ".zip", ".gz", ".tgz", ".bz2", ".xz", ".7z", ".rar", ".zst", ".lz4",
    ".jpg", ".jpeg", ".png", ".gif", ".webp", ".mp3", ".mp4", ".mkv",
    ".avi", ".mov", ".pdf", ".docx", ".xlsx", ".pptx", ".jar", ".whl",
}
# Decompression bomb cap: refuse payloads claiming an original size above
# this, and abort decompression the moment output exceeds the claimed
# original size (exact-size contract, verified by hash afterwards).
MAX_ORIG_SIZE = 999999 * CHUNK


def decide_compress(path, size):
    if size < COMPRESS_MIN_SIZE:
        return False
    if os.path.splitext(path)[1].lower() in INCOMPRESSIBLE_EXTS:
        return False
    with open(path, "rb") as f:
        sample = f.read(COMPRESS_SAMPLE)
    if not sample:
        return False
    return len(gzip.compress(sample, compresslevel=6)) < len(sample) * COMPRESS_MAX_RATIO


def gzip_file(src, dst):
    with open(src, "rb") as fin, open(dst, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw,
                           compresslevel=6, mtime=0) as gz:
            for b in iter(lambda: fin.read(1 << 20), b""):
                gz.write(b)


def gunzip_capped(src, dst, orig_size):
    """Decompress src to dst, aborting if output exceeds orig_size."""
    if orig_size < 0 or orig_size > MAX_ORIG_SIZE:
        raise RuntimeError(f"claimed original size {orig_size} out of bounds")
    written = 0
    with open(src, "rb") as raw, gzip.GzipFile(fileobj=raw, mode="rb") as gz, \
            open(dst, "wb") as out:
        while True:
            b = gz.read(1 << 20)
            if not b:
                break
            written += len(b)
            if written > orig_size:
                raise RuntimeError("decompressed output exceeds claimed "
                                   "original size; refusing (bomb cap)")
            out.write(b)
    if written != orig_size:
        raise RuntimeError(f"decompressed size {written} != claimed {orig_size}")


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
    def __init__(self, host, remote_dir, ssh_config=None, mux=True):
        if not HOST_RE.match(host or ""):
            raise ValueError(f"invalid --host {host!r}: use an ssh config alias "
                             f"or hostname (no leading '-', no spaces/options)")
        require_windows_abs(remote_dir, "--remote-dir")
        self.host = host
        self.remote_dir = remote_dir.rstrip("\\/")
        self.ssh_config = ssh_config
        # Connection reuse: measured small-file transfers are dominated by
        # per-call SSH handshake over slow relay links. ControlMaster=auto
        # keeps one master connection (ControlPersist) that later ssh/scp
        # calls reuse. The control socket lives in a private temp dir
        # (0700); %C hashes host/port/user so aliases never collide and no
        # path-length or weird-character issue arises. Any mux failure
        # falls back to plain connections (see _disable_mux) instead of
        # blocking the transfer.
        self.mux_opts = []
        if mux and os.name != "nt":
            try:
                mux_dir = os.path.join(tempfile.gettempdir(),
                                       f"agent-bridge-mux-{os.getuid()}")
                os.makedirs(mux_dir, mode=0o700, exist_ok=True)
                if os.path.islink(mux_dir):
                    raise OSError("mux dir is a symlink")
                os.chmod(mux_dir, 0o700)
                self.mux_opts = ["-o", "ControlMaster=auto",
                                 "-o", f"ControlPath={mux_dir}/%C",
                                 "-o", "ControlPersist=120"]
            except OSError:
                self.mux_opts = []
        self._build_cmds()

    def _build_cmds(self):
        self.ssh = ["ssh", "-T"] + SSH_OPTS + self.mux_opts
        self.scp = ["scp"] + SSH_OPTS + self.mux_opts
        if self.ssh_config:
            self.ssh += ["-F", self.ssh_config]
            self.scp += ["-F", self.ssh_config]
        self.ssh.append(self.host)

    def _disable_mux(self):
        if self.mux_opts:
            print("warning: ssh connection reuse failed; falling back to "
                  "plain connections", file=sys.stderr, flush=True)
            self.mux_opts = []
            self._build_cmds()
            return True
        return False

    @staticmethod
    def _is_mux_error(text):
        t = (text or "").lower()
        return ("control socket" in t or "mux_client" in t
                or "master process" in t or "controlpath" in t)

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
            if p.returncode != 0 and self.mux_opts and self._is_mux_error(
                    p.stderr.decode("utf-8", "replace")):
                self._disable_mux()
                p = subprocess.run(self.ssh + [cmd], capture_output=True,
                                   timeout=timeout)
        except subprocess.TimeoutExpired:
            raise RuntimeError(f"remote call timed out after {timeout}s "
                               f"(link down, or remote tool hung)")
        err = p.stderr.decode("utf-8", "replace")
        if "audit_failed" in err:
            # The tool call may still succeed, but its audit record did
            # not land; surface that instead of swallowing stderr.
            print(f"warning: remote audit log write failed: {err.strip()[:300]}",
                  file=sys.stderr, flush=True)
        if "config_warning" in err:
            # Invalid grantMode/approvalMode/evidenceMode on the
            # Windows side fell back fail-safe (off/on); the user may
            # believe a protection is on that is not. Surface it.
            for line in err.splitlines():
                if "config_warning" in line:
                    print(f"warning: remote {line.strip()[:300]}",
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
        self._scp([src, dst], timeout, retries)

    def scp_batch(self, srcs, dst_dir, timeout=600, retries=1, group=16):
        """Many sources, one scp invocation per group of chunks.

        Stage-1 call reduction: per-chunk scp paid a full SSH channel
        setup per 128KB chunk, eating the mux benefit on small files.
        Group size is 16 chunks (2MiB), not 64: on a slow relay link
        (~12KB/s measured) a 64-chunk group needs ~11 minutes, past
        the 600s timeout, and retrying the whole group multiplied
        the waste. A batch group gets ONE attempt; on failure the
        caller immediately falls back to per-chunk transfer (push
        re-queries existing chunks first so landed chunks are not
        re-sent; pull hash-checks locally), so a dead/slow batch
        never amplifies into whole-group retries. Callers still
        verify every chunk hash afterwards, so batching changes
        call count only, never a validation point.
        """
        for i in range(0, len(srcs), group):
            self._scp(list(srcs[i:i + group]) + [dst_dir], timeout, retries)

    def _scp(self, args, timeout=600, retries=8):
        # Local source paths starting with '-' would be read as scp options;
        # our staging paths are absolute, and remote specs start with host:.
        # Enforce it instead of assuming it (batch sources included).
        for a in args:
            if a.startswith("-"):
                raise ValueError(f"refusing scp argument starting with '-': {a!r}")
        last_err = ""
        for attempt in range(1, retries + 1):
            try:
                p = subprocess.run(self.scp + args, capture_output=True,
                                   timeout=timeout)
                if p.returncode == 0:
                    return
                err_text = p.stderr.decode("utf-8", "replace")
                if self.mux_opts and self._is_mux_error(err_text):
                    self._disable_mux()
                    continue
                last_err = f"rc={p.returncode}: {err_text[:500]}"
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


def push(bridge, local, dest, max_chunks=None, yes_overwrite=False,
         compress=True, grant_token=None):
    require_windows_abs(dest, "push destination")
    if not os.path.isfile(local):
        raise ValueError(f"local source is not a file: {local}")
    orig_size = os.path.getsize(local)
    orig_sha = sha256_file(local)
    if os.path.getsize(local) != orig_size:
        raise RuntimeError("local file changed size while hashing; re-run")
    # Payload = what actually crosses the link (gzip when it pays).
    # Id stays the ORIGINAL hash (staging identity + incremental key);
    # -Sha256/-Size describe the payload, -OrigSha256/-OrigSize the file
    # recv must reproduce and verify after decompression.
    encoding = "none"
    payload_path, payload_tmp = local, None
    if compress and decide_compress(local, orig_size):
        stage0 = os.path.join(STAGE, "push-" + orig_sha)
        ensure_stage(stage0)
        payload_tmp = os.path.join(stage0, "payload.gz")
        unlink_if_symlink(payload_tmp)
        gzip_file(local, payload_tmp)
        if os.path.getsize(payload_tmp) < orig_size * COMPRESS_MAX_RATIO:
            encoding, payload_path = "gzip", payload_tmp
        else:
            os.remove(payload_tmp)
            payload_tmp = None
    size = os.path.getsize(payload_path)
    sha = sha256_file(payload_path)
    n = (size + CHUNK - 1) // CHUNK if size else 0
    with open(payload_path, "rb") as f:
        chunk_hashes = [sha256_bytes(f.read(CHUNK)) for _ in range(n)]

    def query(hashes_file=None):
        # Chunk hashes travel as a staging FILE, not on the command line:
        # inline, -EncodedCommand expansion hits the Windows ~32K command
        # line limit at roughly 24MB of payload. Encoding params are only
        # sent when compressing, so an uncompressed push speaks the exact
        # old protocol; a compressed push to an old recv fails loudly on
        # the unknown parameter (never silently) and push() retries plain.
        pairs = [("-Mode", "Query"), ("-Id", orig_sha), ("-Dest", dest),
                 ("-Size", size), ("-ChunkSize", CHUNK), ("-Sha256", sha)]
        if encoding == "gzip":
            pairs += [("-Encoding", "gzip"), ("-OrigSize", orig_size),
                      ("-OrigSha256", orig_sha)]
        if hashes_file:
            pairs.append(("-ChunkHashesFile", hashes_file))
        return bridge.run_json(bridge.ps("recv.ps1", *pairs))

    # Merged plan (stage-1 call reduction): hashes file lands in the
    # staging ROOT first (chunk-hashes-<id>-<payloadSha>.txt), then ONE Query returns
    # overwrite + hash-verified existing + confirm token. Previously
    # Query(no hashes) -> scp hashes -> Query(hashes) cost an extra
    # PowerShell cold start. Validation is unchanged: allowlist, params,
    # hash count/format, token binding all still happen in that Query;
    # sending the hashes file before the overwrite gate only touches
    # staging, never the destination. Old recv (rejects the root name
    # with bad_hashes_file) or a missing staging root falls back to the
    # two-Query flow. The confirm token only proves this program saw
    # the plan; a human must approve overwriting.
    stage = os.path.join(STAGE, "push-" + orig_sha)
    ensure_stage(stage)
    hashes_path = None
    if n:
        hashes_path = os.path.join(stage, "chunk-hashes.txt")
        unlink_if_symlink(hashes_path)
        with open(hashes_path, "w", encoding="ascii", newline="\n") as f:
            f.write("\n".join(chunk_hashes) + "\n")
    q = None
    if n:
        # Random suffix: concurrent pushes of identical content share
        # id+payload hashes; without it they would race on one root
        # file (identical content, but one Query's consume would make
        # the other fall back). recv validates the exact shape.
        hashes_name = f"chunk-hashes-{orig_sha}-{sha}-{secrets.token_hex(8)}.txt"
        try:
            bridge.scp_file(hashes_path, bridge.remote_scp_path(
                f"{bridge.remote_dir}\\.staging\\{hashes_name}"),
                retries=1)
            q = query(hashes_name)
        except RuntimeError as e:
            msg = str(e).lower()
            if encoding == "gzip" and "parameter" in msg:
                print("warning: remote recv does not support compression "
                      "(old version); retrying uncompressed", file=sys.stderr,
                      flush=True)
                if payload_tmp and os.path.exists(payload_tmp):
                    os.remove(payload_tmp)
                return push(bridge, local, dest, max_chunks,
                            yes_overwrite=yes_overwrite, compress=False,
                            grant_token=grant_token)
            if "bad_hashes_file" not in msg and "scp failed" not in msg:
                raise
            print("warning: merged plan unavailable (old recv or no "
                  "staging root); falling back to two-Query plan",
                  file=sys.stderr, flush=True)
            q = None
    if q is None:
        try:
            q = query()
        except RuntimeError as e:
            if encoding == "gzip" and "parameter" in str(e).lower():
                print("warning: remote recv does not support compression "
                      "(old version); retrying uncompressed", file=sys.stderr,
                      flush=True)
                if payload_tmp and os.path.exists(payload_tmp):
                    os.remove(payload_tmp)
                return push(bridge, local, dest, max_chunks,
                            yes_overwrite=yes_overwrite, compress=False,
                            grant_token=grant_token)
            raise
        if n and q.get("destSha256") != orig_sha and \
                not (q.get("overwrite") and not yes_overwrite):
            bridge.scp_file(hashes_path, bridge.remote_scp_path(
                f"{bridge.remote_dir}\\.staging\\{orig_sha}\\chunk-hashes.txt"))
            q = query("chunk-hashes.txt")
    check_remote_version(q)
    if q.get("destSha256") == orig_sha:
        # Incremental whole-file skip: destination already holds exactly
        # these bytes. No overwrite happens, so no human gate is needed.
        print(json.dumps({"tool": "transfer", "version": VERSION, "op": "push",
                          "size": orig_size, "sha256": orig_sha,
                          "encoding": encoding, "skippedBytes": orig_size,
                          "sentBytes": 0, "note": "dest already identical"},
                         ensure_ascii=False))
        if payload_tmp and os.path.exists(payload_tmp):
            os.remove(payload_tmp)
        return {"skippedBytes": orig_size}
    if q.get("overwrite") and not yes_overwrite:
        raise SystemExit(
            f"overwrite needs human confirmation: {dest} already exists "
            f"(size={size}). Confirm with a human, then re-run with "
            f"--yes-overwrite.")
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
    # Batch chunk transfer: one scp invocation per 64 chunks instead of
    # one per chunk. Finalize still hash-verifies every chunk and the
    # whole file; a batch failure falls back to per-chunk sends (which
    # resume-skip anything that did land, via the next Query).
    chunk_paths = []
    with open(payload_path, "rb") as f:
        for i in missing:
            f.seek(i * CHUNK)
            data = f.read(CHUNK)
            cpath = os.path.join(stage, f"chunk-{i:06d}")
            unlink_if_symlink(cpath)
            with open(cpath, "wb") as cf:
                cf.write(data)
            chunk_paths.append(cpath)
            sent_bytes += len(data)
    if chunk_paths:
        remote_stage = bridge.remote_scp_path(
            f"{bridge.remote_dir}\\.staging\\{orig_sha}") + "/"
        try:
            bridge.scp_batch(chunk_paths, remote_stage)
            print(f"  {len(chunk_paths)} chunks sent (batch)", flush=True)
        except RuntimeError as e:
            print(f"warning: batch chunk send failed ({e}); "
                  f"falling back to per-chunk", file=sys.stderr, flush=True)
            # A failed batch may still have landed some chunks (scp
            # sends sequentially). Re-query hash-verified existing
            # chunks and skip those instead of re-sending the whole
            # set over the slow link that just failed; the re-plan
            # also refreshes the confirm token. If the re-query
            # itself fails, send everything (correct, just slower).
            landed = set()
            try:
                q2 = query("chunk-hashes.txt" if n else None)
                landed = {i for i in q2.get("existing", [])
                          if isinstance(i, int) and 0 <= i < n}
                if q2.get("confirmToken"):
                    token, token_at = q2["confirmToken"], time.time()
                if landed:
                    print(f"  batch had landed {len(landed)} chunk(s); "
                          f"skipping those", flush=True)
            except RuntimeError:
                landed = set()
            for i, cpath in zip(missing, chunk_paths):
                if i in landed:
                    sent_bytes -= os.path.getsize(cpath)
                    continue
                bridge.scp_file(cpath, bridge.remote_scp_path(
                    f"{bridge.remote_dir}\\.staging\\{orig_sha}\\chunk-{i:06d}"))
                print(f"  chunk {i} sent", flush=True)
        for cpath in chunk_paths:
            os.remove(cpath)
    elapsed = time.time() - t0
    rate = round(sent_bytes / elapsed / 1024, 1) if elapsed and sent_bytes else None
    skipped = sum(min(CHUNK, size - i * CHUNK) for i in existing)
    result = {"tool": "transfer", "version": VERSION, "op": "push",
              "size": orig_size, "sha256": orig_sha, "encoding": encoding,
              "payloadSize": size, "chunks": n, "sentChunks": len(missing),
              "skippedBytes": skipped,
              "sentBytes": sent_bytes, "elapsedSec": round(elapsed, 1),
              "kbPerSec": rate, "kbps": rate}  # kbps kept as legacy alias (it is KiB/s)
    if max_chunks is None:
        if time.time() - token_at > TOKEN_REFRESH_AFTER_SEC:
            # Slow link: the plan token may expire before Finalize.
            # Re-plan (hashes file is still in staging) for a fresh token.
            # If the destination appeared meanwhile and no human approved
            # overwriting it, stop instead of clobbering it.
            q = query("chunk-hashes.txt" if n else None)
            if q.get("overwrite") and not yes_overwrite:
                raise SystemExit(
                    f"overwrite needs human confirmation: {dest} appeared "
                    f"during transfer. Confirm with a human, then re-run "
                    f"with --yes-overwrite (chunks resume).")
            token = q.get("confirmToken") or token
        fin_args = [("-Mode", "Finalize"), ("-Id", orig_sha),
                    ("-ConfirmToken", token)]
        if grant_token:
            fin_args.append(("-GrantToken", grant_token))
        fin = bridge.run_json(bridge.ps("recv.ps1", *fin_args))
        # Grant/approval denials (grant_*, confirm_required) are never
        # auto-retried here: a human-denied or quota-exhausted approval
        # must surface, not loop. run_json already raised on ok=false.
        result["finalize"] = fin
        if fin.get("sha256") != orig_sha:
            raise RuntimeError(f"finalize verify failed: {fin}")
        for name in os.listdir(stage):
            os.remove(os.path.join(stage, name))
        os.rmdir(stage)
    print(json.dumps(result, ensure_ascii=False))
    return result


def pull(bridge, remote, dest, max_chunks=None, compress=True):
    require_windows_abs(remote, "pull source")
    if os.path.isdir(dest):
        raise ValueError(f"local destination is a directory: {dest}")
    # Incremental whole-file skip: ask for the source hash first (Hash
    # mode, no split); if the local dest already holds those exact bytes,
    # transfer nothing. Old send.ps1 lacks Hash mode and refuses loudly;
    # fall through to Split in that case.
    if max_chunks is None and os.path.isfile(dest) and not os.path.islink(dest):
        try:
            h = bridge.run_json(bridge.ps("send.ps1", ("-Mode", "Hash"),
                                          ("-Path", remote)))
            if SHA_RE.match(h.get("sha256") or "") and \
                    sha256_file(dest) == h["sha256"]:
                print(json.dumps({"tool": "transfer", "version": VERSION,
                                  "op": "pull", "size": h.get("size"),
                                  "sha256": h["sha256"],
                                  "skippedBytes": h.get("size"),
                                  "fetchedBytes": 0,
                                  "note": "dest already identical"},
                                 ensure_ascii=False))
                return {"skippedBytes": h.get("size")}
        except RuntimeError:
            pass
    pairs = [("-Mode", "Split"), ("-Path", remote), ("-ChunkSize", CHUNK)]
    if compress:
        pairs.append(("-Compress", 1))
    try:
        q = bridge.run_json(bridge.ps("send.ps1", *pairs))
    except RuntimeError as e:
        if compress and "parameter" in str(e).lower():
            print("warning: remote send does not support compression "
                  "(old version); retrying uncompressed", file=sys.stderr,
                  flush=True)
            return pull(bridge, remote, dest, max_chunks, compress=False)
        raise
    check_remote_version(q)
    sha, size, n = q.get("sha256"), q.get("size"), q.get("chunks")
    encoding = q.get("encoding") or "none"
    orig_size = q.get("origSize", size)
    orig_sha = q.get("origSha256", sha)
    if encoding not in ("none", "gzip") or \
            not isinstance(orig_size, int) or orig_size < 0 or \
            orig_size > MAX_ORIG_SIZE or not SHA_RE.match(orig_sha or ""):
        raise RuntimeError(f"remote returned invalid encoding/orig fields: "
                           f"{encoding!r}/{orig_size!r}/{orig_sha!r}")
    if encoding == "none" and (orig_size != size or orig_sha != sha):
        raise RuntimeError("remote orig fields inconsistent with plain payload")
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
    # Batch fetch first (one scp per 64 chunks); every chunk is still
    # hash-verified locally, and only missing/corrupt chunks go through
    # the per-chunk re-fetch loop below.
    if missing:
        for i in missing:
            unlink_if_symlink(os.path.join(stage, f"chunk-{i:06d}"))
        try:
            bridge.scp_batch(
                [bridge.remote_scp_path(
                    f"{bridge.remote_dir}\\.staging\\{sha}\\chunk-{i:06d}")
                 for i in missing],
                stage + os.sep)
            print(f"  {len(missing)} chunks fetched (batch)", flush=True)
        except RuntimeError as e:
            print(f"warning: batch chunk fetch failed ({e}); "
                  f"falling back to per-chunk", file=sys.stderr, flush=True)
    for i in missing:
        cpath = os.path.join(stage, f"chunk-{i:06d}")
        if not valid_local(i):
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
            if actual != sha:
                raise RuntimeError(f"pull payload sha256 mismatch: {actual} != {sha} "
                                   f"(existing destination left untouched)")
            if encoding == "gzip":
                # Decompress with an exact-size bomb cap, verify the
                # ORIGINAL hash, only then replace the destination.
                plain = tmp_dest + ".plain"
                try:
                    gunzip_capped(tmp_dest, plain, orig_size)
                    actual = sha256_file(plain)
                    if actual != orig_sha:
                        raise RuntimeError(
                            f"pull original sha256 mismatch after decompress: "
                            f"{actual} != {orig_sha} (destination untouched)")
                    os.replace(plain, tmp_dest)
                finally:
                    if os.path.exists(plain):
                        os.remove(plain)
            result["verified"] = True
            result["encoding"] = encoding
            result["origSize"] = orig_size
            result["skippedBytes"] = sum(
                min(CHUNK, size - i * CHUNK)
                for i in range(n) if i not in set(missing))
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
    ap.add_argument("--no-compress", action="store_true",
                    help="disable gzip payload compression")
    ap.add_argument("--no-mux", action="store_true",
                    help="disable ssh connection reuse (ControlMaster)")
    ap.add_argument("--grant-token", default=os.environ.get("AGENT_BRIDGE_GRANT_TOKEN"),
                    help="push only: grant quota token (env AGENT_BRIDGE_GRANT_TOKEN); "
                         "required when the Windows side sets grantMode=required")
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
        bridge = Bridge(a.host, a.remote_dir, a.ssh_config,
                        mux=not a.no_mux and not os.environ.get('AGENT_BRIDGE_NO_MUX'))
        if a.op == "push":
            push(bridge, a.src, a.dst, a.max_chunks, yes_overwrite=a.yes_overwrite,
                 compress=not a.no_compress, grant_token=a.grant_token)
        else:
            pull(bridge, a.src, a.dst, a.max_chunks, compress=not a.no_compress)
    except (RuntimeError, ValueError, OSError) as e:
        sys.exit(f"error: {e}")
