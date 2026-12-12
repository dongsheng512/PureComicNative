#!/usr/bin/env python3
"""Benchmark purecomic-daemon reader.enhance_pages latency and optional PSNR.

Examples:
  python3 scripts/bench-enhance-daemon.py --webp a.webp --jpg b.jpg --compute gpu --tag after
  python3 scripts/bench-enhance-daemon.py --cbz book.cbz --engines realcugan-coreml --compare-baseline out_base
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import struct
import subprocess
import tempfile
import time
import zipfile
import zlib

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_DAEMON = os.path.join(REPO_ROOT, "target/debug/purecomic-daemon")

ENGINE_SPECS = {
    "realcugan-coreml": (2, 0),
    "animevideo-coreml": (4, 0),
    "realesrgan-coreml": (4, 0),
}


class RpcClient:
    def __init__(self, daemon_path: str, work_root: str, resources_dir: str, compute: str):
        env = os.environ.copy()
        if compute in ("gpu", "all"):
            env["PURECOMIC_COREML_COMPUTE"] = compute
        else:
            env.pop("PURECOMIC_COREML_COMPUTE", None)

        self.proc = subprocess.Popen(
            [daemon_path, "--work-root", work_root, "--resources-dir", resources_dir],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=REPO_ROOT,
            env=env,
        )
        self.req_id = 0

    def call(self, method: str, params: dict):
        self.req_id += 1
        rid = self.req_id
        payload = json.dumps({"id": rid, "method": method, "params": params})
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(payload + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            if not line:
                err = self.proc.stderr.read() if self.proc.stderr else ""
                raise RuntimeError(f"daemon EOF on {method}: {err}")
            msg = json.loads(line)
            if msg.get("id") == rid:
                if msg.get("error") is not None:
                    raise RuntimeError(f"RPC error on {method}: {msg['error']}")
                return msg.get("result")

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


def sample_phys_footprint_mb(pid: int) -> float | None:
    try:
        out = subprocess.check_output(["vmmap", "--summary", str(pid)], text=True, stderr=subprocess.DEVNULL)
    except Exception:
        return None
    m = re.search(r"Physical footprint:\s+([0-9.]+)([KMG])", out)
    if not m:
        return None
    val = float(m.group(1))
    unit = m.group(2)
    if unit == "K":
        return round(val / 1024.0, 2)
    if unit == "G":
        return round(val * 1024.0, 2)
    return round(val, 2)


def write_synthetic_png(path: str, width: int = 128, height: int = 192) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            v = 240 if ((x // 16 + y // 16) % 2 == 0) else 32
            raw.extend((v, v, v))
    idat = zlib.compress(bytes(raw), level=1)
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b""))


def compute_psnr(path_a: str, path_b: str) -> float | None:
    try:
        import numpy as np
        from PIL import Image
    except ImportError:
        return None
    a = np.asarray(Image.open(path_a).convert("RGB"), dtype=np.float32)
    b = np.asarray(Image.open(path_b).convert("RGB"), dtype=np.float32)
    if a.shape != b.shape:
        return None
    mse = float(np.mean((a - b) ** 2))
    return 99.0 if mse == 0.0 else round(10.0 * math.log10((255.0**2) / mse), 2)


def main() -> int:
    ap = argparse.ArgumentParser(description="Benchmark purecomic-daemon Core ML latency")
    ap.add_argument("--daemon", default=DEFAULT_DAEMON, help="Path to purecomic-daemon binary")
    ap.add_argument("--resources-dir", default=os.path.join(REPO_ROOT, "third_party"))
    ap.add_argument("--cbz", help="Existing comic archive to benchmark (uses page 0 and optional page 1)")
    ap.add_argument("--webp", help="WebP image to pack as page 0 in a temp CBZ")
    ap.add_argument("--jpg", help="JPG/PNG image to pack as page 1 in a temp CBZ")
    ap.add_argument("--synthetic-page", action="store_true", help="Generate a synthetic PNG page in a temp CBZ")
    ap.add_argument("--check-memory-thresholds", action="store_true", help="Fail with exit 2 if daemon memory exceeds thresholds")
    ap.add_argument("--max-idle-mb", type=float, default=10.0)
    ap.add_argument("--max-post-unload-mb", type=float, default=160.0)
    ap.add_argument(
        "--engines",
        nargs="+",
        default=["realcugan-coreml", "animevideo-coreml", "realesrgan-coreml"],
        choices=list(ENGINE_SPECS.keys()),
    )
    ap.add_argument("--compute", choices=["auto", "gpu", "all"], default="auto")
    ap.add_argument("--tag", default="bench")
    ap.add_argument("--out-dir", help="Directory to save enhanced outputs for visual/PSNR inspection")
    ap.add_argument("--compare-baseline", help="Optional baseline output dir to compute PSNR against")
    args = ap.parse_args()

    if not os.path.isfile(args.daemon):
        raise SystemExit(f"daemon binary not found: {args.daemon}")
    if not args.cbz and not (args.webp or args.jpg or args.synthetic_page):
        raise SystemExit("Provide --cbz, --synthetic-page, or at least one of --webp / --jpg")

    work_root = tempfile.mkdtemp(prefix=f"purecomic_bench_{args.tag}_")
    out_save_dir = args.out_dir or os.path.join(work_root, f"out_{args.tag}")
    os.makedirs(out_save_dir, exist_ok=True)

    try:
        pages: list[tuple[int, str]] = []
        if args.cbz:
            cbz_path = os.path.abspath(args.cbz)
            pages = [(0, "p0"), (1, "p1")]
        else:
            cbz_path = os.path.join(work_root, "bench.cbz")
            with zipfile.ZipFile(cbz_path, "w", compression=zipfile.ZIP_STORED) as zf:
                idx = 0
                if args.webp:
                    zf.write(args.webp, f"{idx:04d}.webp")
                    pages.append((idx, "webp"))
                    idx += 1
                if args.jpg:
                    ext = os.path.splitext(args.jpg)[1] or ".jpg"
                    zf.write(args.jpg, f"{idx:04d}{ext}")
                    pages.append((idx, "jpg"))
                    idx += 1
                if args.synthetic_page and not pages:
                    syn_png = os.path.join(work_root, "synthetic.png")
                    write_synthetic_png(syn_png)
                    zf.write(syn_png, f"{idx:04d}.png")
                    pages.append((idx, "synthetic"))

        client = RpcClient(args.daemon, work_root, args.resources_dir, args.compute)
        client.call("system.ping", {})
        memory_mb: dict[str, float | None] = {
            "idle": sample_phys_footprint_mb(client.proc.pid)
        }
        results_ms: dict[str, object] = {}
        psnr_db: dict[str, float] = {}

        for eng in args.engines:
            scale, noise = ENGINE_SPECS[eng]
            opts = {"engine": eng, "scale": scale, "noiseLevel": noise, "tta": False}
            try:
                t_pre0 = time.perf_counter()
                client.call("reader.preheat_engine", {"options": opts})
                results_ms[f"{eng}/preheat"] = round((time.perf_counter() - t_pre0) * 1000.0, 1)

                for idx, label in pages:
                    t0 = time.perf_counter()
                    res = client.call(
                        "reader.enhance_pages",
                        {"source": cbz_path, "pageIndexes": [idx], "options": opts},
                    )
                    dt = (time.perf_counter() - t0) * 1000.0
                    results_ms[f"{eng}/{label}"] = round(dt, 1)

                    dst = os.path.join(out_save_dir, f"{eng}_{label}.jpg")
                    shutil.copy2(res[0]["path"], dst)
                    if args.compare_baseline:
                        base_file = os.path.join(args.compare_baseline, f"{eng}_{label}.jpg")
                        if os.path.isfile(base_file):
                            val = compute_psnr(base_file, dst)
                            if val is not None:
                                psnr_db[f"{eng}/{label}"] = val
            except Exception as exc:
                results_ms[f"{eng}/error"] = str(exc)

        memory_mb["post_enhance"] = sample_phys_footprint_mb(client.proc.pid)
        client.call("reader.unload_models", {})
        time.sleep(0.3)
        memory_mb["post_unload"] = sample_phys_footprint_mb(client.proc.pid)

        client.close()
        out = {
            "tag": args.tag,
            "compute": args.compute,
            "results_ms": results_ms,
            "memory_mb": memory_mb,
        }
        if psnr_db:
            out["psnr_db"] = psnr_db
        print(json.dumps(out, indent=2, ensure_ascii=False))

        if args.check_memory_thresholds:
            idle_mb = memory_mb.get("idle")
            unload_mb = memory_mb.get("post_unload")
            if idle_mb is None or unload_mb is None:
                print("ERROR: failed to sample daemon physical footprint via vmmap", flush=True)
                return 2
            if idle_mb > args.max_idle_mb:
                print(f"ERROR: idle footprint {idle_mb} MB > {args.max_idle_mb} MB", flush=True)
                return 2
            if unload_mb > args.max_post_unload_mb:
                print(f"ERROR: post-unload footprint {unload_mb} MB > {args.max_post_unload_mb} MB", flush=True)
                return 2
        return 0
    finally:
        if not args.out_dir:
            shutil.rmtree(work_root, ignore_errors=True)
        else:
            # Keep out_dir; remove only daemon work_root
            if work_root != args.out_dir:
                shutil.rmtree(work_root, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
