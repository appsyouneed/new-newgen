#!/usr/bin/env bash
# Setup NVIDIA drivers and CUDA for RTX 5080 on Ubuntu 22.04 / 24.04 / newer
# Attempts to load drivers without reboot using dynamic kernel modules
# NOT for containers (vast.ai / simplepod.io): their driver comes from the host.

set -e

echo "============================================"
echo "  NVIDIA RTX 5080 Setup for Ubuntu 22.04+"
echo "============================================"
echo ""

# Check if running as root
if [ "$EUID" -ne 0 ]; then 
    echo "ERROR: This script must be run as root"
    echo "Run: sudo bash setup-nvidia.sh"
    exit 1
fi

# Containers cannot install kernel drivers; the host provides them.
if [ -f /.dockerenv ] || [ -f /run/.containerenv ] || grep -qaE 'docker|lxc|containerd|kubepods' /proc/1/cgroup 2>/dev/null; then
    echo "This is a container: the NVIDIA driver is provided by the host and cannot be installed here."
    echo "Check it with: nvidia-smi   (if that fails, choose a GPU instance with a working NVIDIA runtime)"
    exit 1
fi

apt-get update -y >/dev/null 2>&1 || true
apt-get install -y pciutils software-properties-common >/dev/null 2>&1 || true

# Step 1: Check current GPU detection
echo "[1/6] Checking GPU detection..."
if lspci | grep -i nvidia | grep -iq "5080"; then
    echo "✓ RTX 5080 detected via lspci"
    lspci | grep -i nvidia
else
    echo "⚠ GPU not detected via lspci - check if card is properly seated"
    lspci | grep -i vga
fi
echo ""

# Step 2: Check if NVIDIA drivers are already installed
echo "[2/6] Checking existing NVIDIA installation..."
if command -v nvidia-smi &>/dev/null; then
    echo "NVIDIA drivers already installed:"
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader || true
else
    echo "No NVIDIA drivers detected"
fi
echo ""

# Step 3: Install NVIDIA drivers (550+ required for RTX 5080/Blackwell)
echo "[3/6] Installing NVIDIA drivers..."
echo "RTX 5080 (Blackwell architecture) requires driver >=550"

# Add graphics-drivers PPA for latest drivers
if ! grep -q "graphics-drivers/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/*; then
    echo "Adding graphics-drivers PPA..."
    add-apt-repository ppa:graphics-drivers/ppa -y
fi

apt update

# Install latest driver (565+ for RTX 50 series)
# Try 565 first (RTX 50 series support), fallback to 550
if apt-cache show nvidia-driver-565 &>/dev/null; then
    echo "Installing nvidia-driver-565 (RTX 50 series optimized)..."
    apt install -y nvidia-driver-565 nvidia-dkms-565
elif apt-cache show nvidia-driver-560 &>/dev/null; then
    echo "Installing nvidia-driver-560..."
    apt install -y nvidia-driver-560 nvidia-dkms-560
else
    echo "Installing nvidia-driver-550 (minimum for Blackwell)..."
    apt install -y nvidia-driver-550 nvidia-dkms-550
fi

# Install CUDA toolkit (12.4+ for RTX 50 series)
echo ""
echo "[4/6] Installing CUDA toolkit..."
apt install -y nvidia-cuda-toolkit

echo ""
echo "[5/6] Attempting to load NVIDIA kernel modules WITHOUT reboot..."

# Remove any existing modules first
modprobe -r nvidia_uvm nvidia_drm nvidia_modeset nvidia 2>/dev/null || true

# Load new modules
if modprobe nvidia; then
    modprobe nvidia_uvm
    modprobe nvidia_modeset
    modprobe nvidia_drm
    echo "✓ NVIDIA kernel modules loaded successfully"
else
    echo "⚠ Could not load NVIDIA modules dynamically"
    echo "  This is normal for new driver installations"
fi

echo ""
echo "[6/6] Testing NVIDIA detection..."
sleep 2

if nvidia-smi &>/dev/null; then
    echo ""
    echo "╔════════════════════════════════════════════╗"
    echo "║  ✓ SUCCESS - GPU is now visible!          ║"
    echo "╚════════════════════════════════════════════╝"
    echo ""
    nvidia-smi
    echo ""
    echo "CUDA version:"
    nvcc --version | grep "release" || echo "(CUDA toolkit installed, nvcc may need path setup)"
    echo ""
    echo "You can now run your app:"
    echo "  bash run.sh -picgen -novidgen"
    exit 0
else
    echo ""
    echo "╔════════════════════════════════════════════╗"
    echo "║  ⚠ DRIVERS INSTALLED BUT REBOOT NEEDED    ║"
    echo "╚════════════════════════════════════════════╝"
    echo ""
    echo "The NVIDIA drivers are installed but require a reboot to activate."
    echo ""
    echo "Option 1: REBOOT (recommended)"
    echo "  sudo reboot"
    echo ""
    echo "Option 2: Try manual module reload (may work)"
    echo "  sudo rmmod nvidia_uvm nvidia_drm nvidia_modeset nvidia"
    echo "  sudo modprobe nvidia nvidia_uvm nvidia_modeset nvidia_drm"
    echo "  nvidia-smi"
    echo ""
    exit 1
fi
