#!/usr/bin/env bash
# Fix OpenCV installation for Ubuntu 22.04 / 24.04 / newer (externally-managed-environment)
# This installs opencv-python into the app venv instead of system-wide

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_VENV="$SCRIPT_DIR/.app-venv"

if [ ! -d "$APP_VENV" ]; then
    echo "[fix-opencv] ERROR: App venv not found at $APP_VENV"
    echo "[fix-opencv] Run setup.sh first to create the venv"
    exit 1
fi

echo "[fix-opencv] Installing opencv-python into app venv..."

# Uninstall any opencv-python-headless first
"$APP_VENV/bin/python" -m pip uninstall -y opencv-python-headless opencv-contrib-python-headless 2>/dev/null

# Install full opencv-python (includes CascadeClassifier support)
if "$APP_VENV/bin/python" -m pip install --no-cache-dir "opencv-python>=4.5.0,<5.0"; then
    echo "[fix-opencv] ✓ opencv-python installed successfully"
    echo "[fix-opencv] Face blending will now work"
else
    echo "[fix-opencv] ERROR: Failed to install opencv-python"
    exit 1
fi
