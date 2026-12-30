#!/usr/bin/env python3
"""Convert next-gen comic SR models (SPAN / APISR / MangaJaNai) to Core ML.

Fixed 512x512 FP16 I/O mlprogram targeting macOS 14+.
Includes:
  - spandrel `pad_to_multiple` nop patch for static 512x512 tracing
  - RRDBNet `PixelUnshuffle` static wrapper (avoids 2x RRDB dynamic trace int error)
  - 256x256 replicate-pad FP16 vs FP32 PSNR check on the inner 128x128 region

Run via uv:
  uv run --with "torch==2.7.0" --with coremltools --with spandrel --with pillow --with numpy \
    python3 scripts/convert-nextgen-coreml.py \
    --model span \
    --weights third_party/.cache/nextgen-coreml/2x_ModernSpanimationV1.pth \
    --out third_party/span-coreml/2x_ModernSpanimationV1.mlpackage
"""

from __future__ import annotations

import argparse
import os
import shutil
import sys
import time
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    import numpy as np

INPUT_SIZE = 512
PATCH_SIZE = 256
INNER_SIZE = 128
PAD_SIZE = (INPUT_SIZE - PATCH_SIZE) // 2  # 128
INNER_MARGIN = (INPUT_SIZE - INNER_SIZE) // 2  # 192

MODEL_SPECS: dict[str, dict[str, object]] = {
    "span": {"expected_scale": 2, "desc": "SPAN 2x (2x_ModernSpanimationV1)"},
    "apisr-2x": {"expected_scale": 2, "desc": "APISR RRDB 2x"},
    "apisr-4x": {"expected_scale": 4, "desc": "APISR RRDB 4x"},
    "mangajanai": {"expected_scale": 2, "desc": "IllustrationJaNai V3detail SPAN_S 2x"},
}


def patch_spandrel_padding() -> None:
    """Disable dynamic pad_to_multiple branches for static 512x512 tracing."""
    import spandrel.architectures.__arch_helpers.padding as pad_mod

    def _nop_pad_to_multiple(tensor, multiple, *, mode="reflect", value=0.0):
        return tensor

    pad_mod.pad_to_multiple = _nop_pad_to_multiple

    try:
        import spandrel.architectures.ESRGAN.__arch.RRDB as rrdb_mod

        if hasattr(rrdb_mod, "pad_to_multiple"):
            rrdb_mod.pad_to_multiple = _nop_pad_to_multiple
    except Exception:
        pass


def wrap_for_static_trace(net):
    """Wrap 2x RRDBNet (shuffle_factor > 1) with static PixelUnshuffle."""
    import torch

    shuffle_factor = getattr(net, "shuffle_factor", None)
    if shuffle_factor and int(shuffle_factor) > 1 and hasattr(net, "model"):
        factor = int(shuffle_factor)
        if INPUT_SIZE % factor != 0:
            raise ValueError(f"INPUT_SIZE={INPUT_SIZE} must be divisible by shuffle_factor={factor}")

        class _RRDBPixelUnshuffleWrapper(torch.nn.Module):
            def __init__(self, inner_model: torch.nn.Module, downscale_factor: int):
                super().__init__()
                self.unshuffle = torch.nn.PixelUnshuffle(downscale_factor)
                self.model = inner_model

            def forward(self, x: torch.Tensor) -> torch.Tensor:
                return self.model(self.unshuffle(x))

        print(f"wrapping RRDBNet with static PixelUnshuffle(factor={factor})")
        return _RRDBPixelUnshuffleWrapper(net.model, factor).eval()

    return net.eval()


def make_test_patch(sample_path: str | None) -> "np.ndarray":
    """Return float32 RGB patch of shape (1, 3, 256, 256) in [0, 1]."""
    import numpy as np

    if sample_path:
        from PIL import Image

        with Image.open(sample_path) as im:
            rgb = im.convert("RGB")
            w, h = rgb.size
            if w < PATCH_SIZE or h < PATCH_SIZE:
                rgb = rgb.resize((max(w, PATCH_SIZE), max(h, PATCH_SIZE)), Image.Resampling.BICUBIC)
                w, h = rgb.size
            left = (w - PATCH_SIZE) // 2
            top = (h - PATCH_SIZE) // 2
            crop = rgb.crop((left, top, left + PATCH_SIZE, top + PATCH_SIZE))
            arr = np.asarray(crop, dtype=np.float32) / 255.0
            return np.transpose(arr, (2, 0, 1))[None, ...]

    # Deterministic manga-like synthetic pattern: gradient + crisp ink lines + screentone dots
    yy, xx = np.mgrid[0:PATCH_SIZE, 0:PATCH_SIZE].astype(np.float32)
    base = 0.85 - 0.55 * (yy / float(PATCH_SIZE))
    grid_line = ((np.abs((xx % 32) - 16) < 1.2) | (np.abs((yy % 48) - 24) < 1.2)).astype(np.float32)
    diag = (np.abs(((xx + yy) % 64) - 32) < 1.5).astype(np.float32)
    dots = (((xx.astype(np.int32) % 4 == 0) & (yy.astype(np.int32) % 4 == 0)) * (xx > PATCH_SIZE // 2)).astype(
        np.float32
    )
    r = np.clip(base - 0.65 * grid_line - 0.45 * diag - 0.35 * dots, 0.0, 1.0)
    g = np.clip(base * 0.96 - 0.65 * grid_line - 0.30 * diag - 0.35 * dots + 0.08 * (xx / PATCH_SIZE), 0.0, 1.0)
    b = np.clip(base * 0.92 - 0.65 * grid_line - 0.15 * diag - 0.35 * dots + 0.12 * (1.0 - xx / PATCH_SIZE), 0.0, 1.0)
    rgb = np.stack([r, g, b], axis=0)
    return rgb[None, ...].astype(np.float32)


def compute_psnr(ref: "np.ndarray", test: "np.ndarray") -> float:
    """Compute PSNR in dB for float arrays in [0, 1]."""
    import numpy as np

    if not np.isfinite(test).all():
        return float("nan")
    if not np.isfinite(ref).all():
        return float("nan")
    diff = np.clip(ref.astype(np.float64), 0.0, 1.0) - np.clip(test.astype(np.float64), 0.0, 1.0)
    mse = float(np.mean(diff * diff))
    if mse <= 1e-12:
        return float("inf")
    return float(10.0 * np.log10(1.0 / mse))


def main() -> int:
    ap = argparse.ArgumentParser(description="Convert next-gen SR models to Core ML FP16 mlpackage")
    ap.add_argument("--model", required=True, choices=sorted(MODEL_SPECS.keys()))
    ap.add_argument("--weights", required=True, help="Path to source .pth weights")
    ap.add_argument("--out", required=True, help="Output .mlpackage path")
    ap.add_argument("--sample", default=None, help="Optional sample image path for PSNR verification")
    ap.add_argument("--min-psnr", type=float, default=35.0, help="Minimum required FP16 vs FP32 PSNR in dB")
    args = ap.parse_args()

    if not os.path.isfile(args.weights):
        print(f"error: weights not found: {args.weights}", file=sys.stderr)
        return 1

    import coremltools as ct
    import numpy as np
    import spandrel
    import torch
    import torch.nn.functional as F

    spec = MODEL_SPECS[args.model]
    expected_scale = int(spec["expected_scale"])
    print(f"loading {spec['desc']} from {args.weights}")

    patch_spandrel_padding()

    descriptor = spandrel.ModelLoader().load_from_file(args.weights)
    scale = int(descriptor.scale)
    if scale != expected_scale:
        print(f"error: expected scale {expected_scale}x for {args.model}, got {scale}x", file=sys.stderr)
        return 1

    raw_net = descriptor.model.cpu().eval()
    wrapped = wrap_for_static_trace(raw_net)

    example = torch.zeros(1, 3, INPUT_SIZE, INPUT_SIZE, dtype=torch.float32)
    with torch.no_grad():
        check_out = wrapped(example)
    expected_out_shape = (1, 3, INPUT_SIZE * scale, INPUT_SIZE * scale)
    if tuple(check_out.shape) != expected_out_shape:
        print(f"error: unexpected output shape {tuple(check_out.shape)}, expected {expected_out_shape}", file=sys.stderr)
        return 1
    print(f"pytorch check ok: {tuple(example.shape)} -> {tuple(check_out.shape)}")

    t0 = time.perf_counter()
    with torch.no_grad():
        traced = torch.jit.trace(wrapped, example, strict=True)
    print(f"traced in {time.perf_counter() - t0:.2f}s")

    t1 = time.perf_counter()
    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="input", shape=example.shape, dtype=np.float16)],
        outputs=[ct.TensorType(name="output", dtype=np.float16)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS14,
    )
    print(f"converted in {time.perf_counter() - t1:.2f}s")

    out_dir = os.path.dirname(os.path.abspath(args.out))
    os.makedirs(out_dir, exist_ok=True)
    if os.path.exists(args.out):
        shutil.rmtree(args.out) if os.path.isdir(args.out) else os.remove(args.out)
    mlmodel.save(args.out)
    print(f"saved {args.out}")

    # Numerical check: 256x256 patch replicate-padded to 512x512; compare inner 128x128 region
    patch_f32 = make_test_patch(args.sample)
    patch_t = torch.from_numpy(patch_f32)
    padded_t = F.pad(patch_t, (PAD_SIZE, PAD_SIZE, PAD_SIZE, PAD_SIZE), mode="replicate")
    padded_np = padded_t.numpy().astype(np.float32)

    with torch.no_grad():
        ref_full = wrapped(padded_t).numpy().astype(np.float32)

    cml = ct.models.MLModel(args.out, compute_units=ct.ComputeUnit.ALL)
    ml_spec = cml.get_spec()
    print(f"coreml I/O: {ml_spec.description.input[0].name} -> {ml_spec.description.output[0].name}")

    got_full = cml.predict({"input": padded_np.astype(np.float16)})["output"]

    y0 = INNER_MARGIN * scale
    y1 = (INNER_MARGIN + INNER_SIZE) * scale
    ref_inner = ref_full[:, :, y0:y1, y0:y1]
    got_inner = got_full[:, :, y0:y1, y0:y1]

    if not np.isfinite(got_inner).all():
        print("FAIL: Core ML output contains NaN/Inf in inner verification crop", file=sys.stderr)
        return 1

    psnr = compute_psnr(ref_inner, got_inner)
    src_desc = args.sample if args.sample else "synthetic"
    print(
        f"verify[{src_desc}] pad {PATCH_SIZE}->{INPUT_SIZE} replicate, "
        f"inner {INNER_SIZE}->{INNER_SIZE * scale}: PSNR = {psnr:.2f} dB (min {args.min_psnr:.2f} dB)"
    )

    if np.isnan(psnr) or psnr < args.min_psnr:
        print(f"FAIL: PSNR {psnr:.2f} dB below threshold {args.min_psnr:.2f} dB", file=sys.stderr)
        return 1

    print(f"OK {args.model}: {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
