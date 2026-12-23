#!/usr/bin/env python3
import sys
import torch
import torch.nn as nn
import torch.nn.functional as F

fails = []

def check(name, ok, detail=""):
    print(f"  [{'OK' if ok else 'FAIL'}] {name} {detail}")
    if not ok:
        fails.append(name)

def rel(a, b):
    a, b = a.float(), b.float()
    return ((a - b).norm() / b.norm().clamp_min(1e-12)).item()

def lap_var(x):
    k = torch.tensor([[0, 1, 0], [1, -4, 1], [0, 1, 0]], dtype=torch.float32, device=x.device).view(1, 1, 3, 3)
    c = x.shape[1]
    return F.conv2d(x.float(), k.repeat(c, 1, 1, 1), padding=1, groups=c).var().item()

print("torch", torch.__version__, "| cuda", torch.version.cuda, "| cudnn", torch.backends.cudnn.version())
if not torch.cuda.is_available():
    print("  [FAIL] CUDA is not available to torch")
    sys.exit(1)

dev = torch.device("cuda:0")
cc = torch.cuda.get_device_capability(0)
print("GPU:", torch.cuda.get_device_name(0), "| compute capability", cc)
arches = torch.cuda.get_arch_list()
check("torch build has kernels for this GPU",
      f"sm_{cc[0]}{cc[1]}" in arches or f"compute_{cc[0]}{cc[1]}" in arches, f"{arches}")

torch.backends.cuda.matmul.allow_tf32 = False
torch.backends.cudnn.allow_tf32 = False
torch.manual_seed(0)

a = torch.randn(2048, 2048, device=dev); b = torch.randn(2048, 2048, device=dev)
e = rel(a.bfloat16() @ b.bfloat16(), a @ b)
check("bf16 matmul matches fp32", e < 0.02, f"(rel err {e:.4f})")

conv = nn.Conv2d(64, 64, 3, padding=1).to(dev)
x = torch.randn(1, 64, 128, 128, device=dev)
with torch.no_grad():
    ref = conv(x)
    with torch.autocast("cuda", dtype=torch.bfloat16):
        out = conv(x)
e = rel(out, ref)
check("cuDNN bf16 conv matches fp32", e < 0.03, f"(rel err {e:.4f})")

try:
    from torch.nn.attention import sdpa_kernel, SDPBackend
    q, k, v = (torch.randn(1, 8, 1024, 64, device=dev, dtype=torch.bfloat16) for _ in range(3))
    ref = F.scaled_dot_product_attention(q.float(), k.float(), v.float())
    for nm, be in (("flash", SDPBackend.FLASH_ATTENTION), ("mem-efficient", SDPBackend.EFFICIENT_ATTENTION),
                   ("math", SDPBackend.MATH)):
        try:
            with sdpa_kernel(be):
                o = F.scaled_dot_product_attention(q, k, v)
            e = rel(o, ref)
            check(f"SDPA backend '{nm}' matches fp32", e < 0.02, f"(rel err {e:.4f})")
        except RuntimeError as ex:
            print(f"  [skip] SDPA backend '{nm}' unavailable: {str(ex)[:80]}")
except Exception as ex:
    check("SDPA test", False, str(ex)[:120])

# Decoder-like block (conv/groupnorm/silu/upsample): bf16 must not lose sharpness vs fp32.
class Dec(nn.Module):
    def __init__(self):
        super().__init__()
        self.c1 = nn.Conv2d(4, 64, 3, padding=1); self.n1 = nn.GroupNorm(8, 64)
        self.c2 = nn.Conv2d(64, 64, 3, padding=1); self.n2 = nn.GroupNorm(8, 64)
        self.c3 = nn.Conv2d(64, 3, 3, padding=1)
    def forward(self, z):
        h = F.silu(self.n1(self.c1(z)))
        h = F.interpolate(h, scale_factor=2, mode="nearest")
        h = F.silu(self.n2(self.c2(h)))
        return self.c3(h)

m = Dec().to(dev).eval()
z = torch.randn(1, 4, 64, 64, device=dev)
with torch.no_grad():
    ref = m(z)
    out = m.to(torch.bfloat16)(z.to(torch.bfloat16))
e = rel(out, ref)
ratio = lap_var(out) / max(lap_var(ref), 1e-12)
check("bf16 decoder block matches fp32", e < 0.08, f"(rel err {e:.4f})")
check("bf16 decoder block keeps sharpness", 0.85 < ratio < 1.15, f"(detail ratio {ratio:.3f}, 1.0 = identical)")

try:
    import torchvision
    from torchvision.ops import nms
    check("torchvision ops import", True, torchvision.__version__)
except Exception as ex:
    check("torchvision ops import", False, str(ex)[:120])

print("")
if fails:
    print("SELF-TEST FAILED:", ", ".join(fails))
    sys.exit(1)
print("SELF-TEST PASSED")
