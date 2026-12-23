#!/usr/bin/env bash
# Quick GPU diagnostic - check if NVIDIA GPU is visible

echo "=== GPU Detection Diagnostic ==="
echo ""

echo "1. PCI devices (looking for NVIDIA):"
if lspci | grep -i nvidia; then
    echo "   ✓ NVIDIA GPU found in PCI"
else
    echo "   ✗ No NVIDIA GPU in PCI (card may not be seated properly)"
fi
echo ""

echo "2. NVIDIA driver status:"
if command -v nvidia-smi &>/dev/null; then
    if nvidia-smi &>/dev/null; then
        echo "   ✓ nvidia-smi works - GPU is accessible"
        nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
    else
        echo "   ✗ nvidia-smi installed but fails (driver issue)"
        nvidia-smi 2>&1 | head -5
    fi
else
    echo "   ✗ nvidia-smi not found (no NVIDIA drivers installed)"
fi
echo ""

echo "3. NVIDIA kernel modules:"
if lsmod | grep -q nvidia; then
    echo "   ✓ NVIDIA modules loaded:"
    lsmod | grep nvidia | awk '{print "     " $1}'
else
    echo "   ✗ No NVIDIA kernel modules loaded"
fi
echo ""

echo "4. Python/PyTorch CUDA detection:"
if command -v python3 &>/dev/null; then
    python3 -c "import torch; print(f'   PyTorch: {torch.__version__}'); print(f'   CUDA available: {torch.cuda.is_available()}'); print(f'   CUDA version: {torch.version.cuda if torch.cuda.is_available() else \"N/A\"}'); print(f'   Device count: {torch.cuda.device_count()}'); print(f'   Device name: {torch.cuda.get_device_name(0) if torch.cuda.is_available() else \"N/A\"}')" 2>/dev/null || echo "   ✗ PyTorch not installed or import failed"
else
    echo "   ✗ Python3 not found"
fi
echo ""

echo "=== Summary ==="
if command -v nvidia-smi &>/dev/null && nvidia-smi &>/dev/null; then
    echo "✓ GPU is ready - you can run the app"
else
    echo "✗ GPU not accessible - run: sudo bash setup-nvidia.sh"
fi
