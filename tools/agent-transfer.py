#!/usr/bin/env python3
"""agent-bridge transfer v2.0.0 - chunked resumable push/pull over SSH.

Runs on the agent side. Chunks move as files via scp (binary stdin
streaming proved unreliable on slow relay links); Query/Finalize control
calls go over ssh and return JSON. Every chunk carries its own SHA256:
a corrupted chunk is detected and re-sent alone, and re-running the same
command resumes by transferring only missing/invalid chunks.

Write gate: push first runs recv Query (the plan step), which validates
the destination against the remote allowlist and returns a one-time
confirm token. Finalize must echo that token back, so a write can never
happen without the plan having been seen. Orchestrators should surface
the plan (dest, size, overwrite) to a human before finalizing.

Configuration (flags override env):
  --host        SSH host alias          (env AGENT_BRIDGE_HOST)
  --remote-dir  tools dir on Windows    (env AGENT_BRIDGE_REMOTE_DIR)
  --ssh-config  ssh config path         (env AGENT_BRIDGE_SSH_CONFIG)

Usage:
  agent-transfer.py push <local_file> <remote_dest_path>
  agent-transfer.py pull <remote_path> <local_dest>
"""
import argparse, hashlib, json, os, subprocess, sys, time

VERSION = "2.0.0"
CHUNK = 131072  # 128KB: larger chunks get cut by slow relay links (measured)
STAGE = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".staging")


class Bridge:
    def __init__(self, host, remote_dir, ssh_config=None):
        self.host = host
        self.remote_dir = remote_dir.rstrip("\\/")
        self.ssh = ["ssh", "-T"]
        self.scp = ["scp"]
        if ssh_config:
            self.ssh += ["-F", ssh_config]
            self.scp += ["-F", ssh_config]
        self.ssh.append(host)

    def ps(self, script, *args):
        return (f'powershell -NoProfile -ExecutionPolicy Bypass '
                f'-File "{self.remote_dir}\\{script}" ' + " ".join(args))

    def run_json(self, cmd, timeout=300):
        p = subprocess.run(self.ssh + [cmd], capture_output=True, timeout=timeout)
        out = p.stdout.decode("utf-8", "replace").strip()
        if not out:
            raise RuntimeError(f"empty remote reply rc={p.returncode}: "
                               f"{p.stderr.decode('utf-8', 'replace')[:500]}")
        result = json.loads(out.splitlines()[-1])
        if p.returncode != 0 or result.get("ok") is False:
            raise RuntimeError(f"remote refused: {json.dumps(result, ensure_ascii=False)}")
        return result

    def scp_file(self, src, dst, timeout=600, retries=8):
        last = None
        for attempt in range(1, retries + 1):
            p = subprocess.run(self.scp + [src, dst], capture_output=True, timeout=timeout)
            if p.returncode == 0:
                return
            last = p
            print(f"  scp attempt {attempt} failed rc={p.returncode}, retrying", flush=True)
            time.sleep(8)
        raise RuntimeError(f"scp failed after {retries} attempts rc={last.returncode}: "
                           f"{last.stderr.decode('utf-8', 'replace')[:500]}")

    def remote_scp_path(self, win_path):
        return f"{self.host}:" + win_path.replace("\\", "/")


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def push(bridge, local, dest, max_chunks=None):
    size = os.path.getsize(local)
    sha = sha256_file(local)
    n = (size + CHUNK - 1) // CHUNK if size else 0
    with open(local, "rb") as f:
        chunk_hashes = [sha256_bytes(f.read(CHUNK)) for _ in range(n)]
    q = bridge.run_json(bridge.ps(
        "recv.ps1", "-Mode Query", f"-Id {sha}", f'-Dest "{dest}"',
        f"-Size {size}", f"-ChunkSize {CHUNK}", f"-Sha256 {sha}",
        f"-ChunkHashes {','.join(chunk_hashes)}"))
    token = q["confirmToken"]
    existing = set(q["existing"])
    missing = [i for i in range(n) if i not in existing]
    print(f"push {local} -> {dest}: size={size} chunks={n} existing={len(existing)} "
          f"missing={len(missing)} overwrite={q.get('overwrite')}", flush=True)
    if max_chunks is not None:
        missing = missing[:max_chunks]
        print(f"(simulated interrupt: sending only first {len(missing)} missing chunks)", flush=True)
    stage = os.path.join(STAGE, sha)
    os.makedirs(stage, exist_ok=True)
    sent_bytes = 0
    t0 = time.time()
    with open(local, "rb") as f:
        for i in missing:
            f.seek(i * CHUNK)
            data = f.read(CHUNK)
            cpath = os.path.join(stage, f"chunk-{i:06d}")
            with open(cpath, "wb") as cf:
                cf.write(data)
            bridge.scp_file(cpath, bridge.remote_scp_path(
                f"{bridge.remote_dir}\\.staging\\{sha}\\chunk-{i:06d}"))
            os.remove(cpath)
            sent_bytes += len(data)
            print(f"  chunk {i} sent ({len(data)} bytes)", flush=True)
    elapsed = time.time() - t0
    result = {"tool": "transfer", "version": VERSION, "op": "push", "size": size,
              "sha256": sha, "chunks": n, "sentChunks": len(missing),
              "sentBytes": sent_bytes, "elapsedSec": round(elapsed, 1),
              "kbps": round(sent_bytes / elapsed / 1024, 1) if elapsed and sent_bytes else None}
    if max_chunks is None:
        fin = bridge.run_json(bridge.ps("recv.ps1", "-Mode Finalize",
                                        f"-Id {sha}", f"-ConfirmToken {token}"))
        result["finalize"] = fin
        if fin.get("sha256") != sha:
            raise RuntimeError(f"finalize verify failed: {fin}")
        try:
            os.rmdir(stage)
        except OSError:
            pass
    print(json.dumps(result, ensure_ascii=False))
    return result


def pull(bridge, remote, dest, max_chunks=None):
    q = bridge.run_json(bridge.ps("send.ps1", "-Mode Split",
                                  f'-Path "{remote}"', f"-ChunkSize {CHUNK}"))
    sha, size, n = q["sha256"], q["size"], q["chunks"]
    chunk_hashes = q.get("chunkHashes") or []
    stage = os.path.join(STAGE, sha)
    os.makedirs(stage, exist_ok=True)

    def valid_local(i):
        cpath = os.path.join(stage, f"chunk-{i:06d}")
        if not os.path.exists(cpath):
            return False
        if i < len(chunk_hashes):
            return sha256_file(cpath) == chunk_hashes[i]
        return os.path.getsize(cpath) == min(CHUNK, size - i * CHUNK)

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
    result = {"tool": "transfer", "version": VERSION, "op": "pull", "size": size,
              "sha256": sha, "chunks": n, "fetchedChunks": len(missing),
              "fetchedBytes": got_bytes, "elapsedSec": round(elapsed, 1),
              "kbps": round(got_bytes / elapsed / 1024, 1) if elapsed and got_bytes else None}
    if max_chunks is None:
        os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
        with open(dest, "wb") as out:
            for i in range(n):
                with open(os.path.join(stage, f"chunk-{i:06d}"), "rb") as f:
                    out.write(f.read())
        actual = sha256_file(dest)
        result["verified"] = (actual == sha)
        if actual != sha:
            raise RuntimeError(f"pull sha256 mismatch: {actual} != {sha}")
        for f in os.listdir(stage):
            os.remove(os.path.join(stage, f))
        os.rmdir(stage)
        bridge.run_json(bridge.ps("send.ps1", "-Mode Cleanup", f"-Id {sha}"))
    print(json.dumps(result, ensure_ascii=False))
    return result


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("op", choices=["push", "pull"])
    ap.add_argument("src"); ap.add_argument("dst")
    ap.add_argument("--host", default=os.environ.get("AGENT_BRIDGE_HOST"))
    ap.add_argument("--remote-dir", default=os.environ.get("AGENT_BRIDGE_REMOTE_DIR"))
    ap.add_argument("--ssh-config", default=os.environ.get("AGENT_BRIDGE_SSH_CONFIG"))
    ap.add_argument("--max-chunks", type=int, default=None)
    a = ap.parse_args()
    if not a.host or not a.remote_dir:
        sys.exit("set --host/--remote-dir or AGENT_BRIDGE_HOST/AGENT_BRIDGE_REMOTE_DIR")
    bridge = Bridge(a.host, a.remote_dir, a.ssh_config)
    (push if a.op == "push" else pull)(bridge, a.src, a.dst, a.max_chunks)
