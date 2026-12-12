#!/usr/bin/env python3
"""Convert Real-CUGAN .mlpackage models to FP16 I/O and precompile .i420.mlmodelc.

Requires:
  uv run --python 3.12 --with coremltools --with numpy python3 scripts/convert-realcugan-fp16-io.py --verify
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import tempfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_DIR = os.path.join(REPO_ROOT, "third_party/realcugan-coreml")
STEMS = [
    "up2x_conservative",
    "up2x_denoise1x",
    "up2x_denoise2x",
    "up2x_denoise3x",
]


def convert_pkg_fp16_io(src_pkg: str, dst_pkg: str) -> None:
    import coremltools as ct
    from coremltools.proto import FeatureTypes_pb2 as ft
    from coremltools.proto import MIL_pb2

    spec = ct.utils.load_spec(os.path.join(src_pkg, "Data/com.apple.CoreML/model.mlmodel"))
    for feat in list(spec.description.input) + list(spec.description.output):
        if feat.type.HasField("multiArrayType"):
            feat.type.multiArrayType.dataType = ft.ArrayFeatureType.FLOAT16

    prog = spec.mlProgram
    fn = prog.functions["main"]
    for inp in fn.inputs:
        if inp.type.HasField("tensorType") and inp.type.tensorType.dataType == MIL_pb2.DataType.FLOAT32:
            inp.type.tensorType.dataType = MIL_pb2.DataType.FLOAT16

    block = fn.block_specializations[fn.opset]
    dtype_consts_to_fp16: set[str] = set()
    for op in block.operations:
        if op.type == "cast" and len(op.outputs) == 1 and op.outputs[0].name == block.outputs[0]:
            if "dtype" in op.inputs:
                for arg in op.inputs["dtype"].arguments:
                    dtype_consts_to_fp16.add(arg.name)
            op.outputs[0].type.tensorType.dataType = MIL_pb2.DataType.FLOAT16

    for op in block.operations:
        if op.type == "const" and len(op.outputs) == 1 and op.outputs[0].name in dtype_consts_to_fp16:
            op.attributes["val"].immediateValue.tensor.strings.values[0] = "fp16"

    if os.path.exists(dst_pkg):
        shutil.rmtree(dst_pkg)
    new_model = ct.models.MLModel(
        spec,
        weights_dir=os.path.join(src_pkg, "Data/com.apple.CoreML/weights"),
        skip_model_load=True,
    )
    new_model.save(dst_pkg)


def verify_psnr_gpu(orig_pkg: str, fp16_pkg: str) -> float:
    import coremltools as ct
    import numpy as np

    m_orig = ct.models.MLModel(orig_pkg, compute_units=ct.ComputeUnit.CPU_AND_GPU)
    m_fp16 = ct.models.MLModel(fp16_pkg, compute_units=ct.ComputeUnit.CPU_AND_GPU)
    rng = np.random.default_rng(42)
    x_f32 = rng.uniform(0.0, 1.0, size=(1, 3, 420, 420)).astype(np.float32)
    y_orig = m_orig.predict({"input": x_f32})["output"]
    y_fp16 = m_fp16.predict({"input": x_f32.astype(np.float16)})["output"]
    mse = float(np.mean((y_orig.astype(np.float32) - y_fp16.astype(np.float32)) ** 2))
    return 99.0 if mse == 0.0 else float(10.0 * np.log10(1.0 / mse))


def main() -> int:
    ap = argparse.ArgumentParser(description="Convert Real-CUGAN .mlpackage to FP16 I/O and precompile")
    ap.add_argument("--src-dir", default=DEFAULT_DIR, help="Source dir containing up2x_*.mlpackage")
    ap.add_argument("--dst-dir", default=DEFAULT_DIR, help="Destination dir for .mlpackage and .i420.mlmodelc")
    ap.add_argument("--verify", action="store_true", help="Verify FP16 vs source PSNR on Metal GPU")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory() as tmp:
        for stem in STEMS:
            src_pkg = os.path.join(args.src_dir, f"{stem}.mlpackage")
            if not os.path.isdir(src_pkg):
                print(f"skip {stem}: missing {src_pkg}")
                continue
            tmp_pkg = os.path.join(tmp, f"{stem}.mlpackage")
            convert_pkg_fp16_io(src_pkg, tmp_pkg)
            if args.verify:
                psnr = verify_psnr_gpu(src_pkg, tmp_pkg)
                print(f"{stem}: PSNR = {psnr:.2f} dB")
                if psnr < 50.0:
                    raise RuntimeError(f"{stem} PSNR too low ({psnr:.2f} dB), aborting")

            dst_pkg = os.path.join(args.dst_dir, f"{stem}.mlpackage")
            if os.path.exists(dst_pkg):
                shutil.rmtree(dst_pkg)
            shutil.copytree(tmp_pkg, dst_pkg)

            comp_out = os.path.join(tmp, f"comp_{stem}")
            os.makedirs(comp_out, exist_ok=True)
            subprocess.run(["xcrun", "coremlcompiler", "compile", dst_pkg, comp_out], check=True)
            dst_c = os.path.join(args.dst_dir, f"{stem}.i420.mlmodelc")
            if os.path.exists(dst_c):
                shutil.rmtree(dst_c)
            shutil.copytree(os.path.join(comp_out, f"{stem}.mlmodelc"), dst_c)
            print(f"installed {dst_pkg} + {dst_c}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
