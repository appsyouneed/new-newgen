#!/usr/bin/env python3
"""
Read-only check: which Qwen transformer weights can be stored as float8_e4m3fn
and converted back to bf16 with ZERO change (bit-exact)?

If (nearly) all large Linear weights are exact, fp8 storage + bf16 compute is a
lossless way to halve the weight traffic that limits low-resolution picgen.
Any weight that is NOT exact would stay bf16, so nothing is ever approximated.

Usage (use the app venv):
    .app-venv/bin/python fp8_exactness_scan.py
    .app-venv/bin/python fp8_exactness_scan.py /path/to/transformer_dir
Nothing is written or modified.
"""
import glob
import os
import sys

import torch
from safetensors import safe_open

root = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "models", "Qwen-Image-Edit-2511", "transformer")
files = sorted(glob.glob(os.path.join(root, "*.safetensors")))
if not files:
    sys.exit(f"no .safetensors files found in {root}")
fp8 = torch.float8_e4m3fn

exact_elems = inexact_elems = other_bytes = 0
bad = []
n_exact = n_inexact = 0
for f in files:
    print(f"scanning {os.path.basename(f)} ...", flush=True)
    with safe_open(f, framework="pt", device="cpu") as sf:
        for name in sf.keys():
            t = sf.get_tensor(name)
            if t.ndim != 2 or t.dtype not in (torch.bfloat16, torch.float16, torch.float32):
                other_bytes += t.numel() * t.element_size()
                continue
            r = t.to(fp8).to(t.dtype)
            if torch.equal(r, t):
                exact_elems += t.numel()
                n_exact += 1
            else:
                inexact_elems += t.numel()
                n_inexact += 1
                mism = (r != t).float().mean().item()
                err = (r.float() - t.float()).abs().nan_to_num(nan=float("inf")).max().item()
                bad.append((t.numel(), name, mism, err))

tot = exact_elems + inexact_elems
print("\n=== RESULT ===")
print(f"2-D weight matrices: {n_exact + n_inexact}  (exact in fp8: {n_exact}, NOT exact: {n_inexact})")
print(f"elements exact in fp8: {exact_elems / 1e9:.2f} B of {tot / 1e9:.2f} B "
      f"({100.0 * exact_elems / max(1, tot):.2f}%)")
print(f"fp8 storage of exact weights: {exact_elems / 1024**3:.1f} GB "
      f"(bf16 would be {exact_elems * 2 / 1024**3:.1f} GB)")
print(f"other tensors (kept bf16): {other_bytes / 1024**3:.2f} GB")
if bad:
    print("\nlargest NOT-exact matrices (these would stay bf16):")
    for numel, name, mism, err in sorted(bad, reverse=True)[:15]:
        print(f"  {name}: {numel / 1e6:.1f} M elems, {100 * mism:.2f}% of values differ, max abs err {err:.4g}")
