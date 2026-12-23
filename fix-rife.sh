#!/usr/bin/env bash
# Fix RIFE model installation - downloads missing model directory
# Run this on Ubuntu: bash fix-rife.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TRAIN_LOG="$SCRIPT_DIR/train_log"

echo "[fix-rife] Checking RIFE installation..."

# Check if model directory is missing
if [ ! -d "$TRAIN_LOG/model" ]; then
    echo "[fix-rife] model directory missing — downloading from Practical-RIFE..."
    
    # Clone RIFE repo to temp location
    TMP_RIFE="/tmp/rife-$$"
    rm -rf "$TMP_RIFE"
    
    if ! git clone --depth 1 https://github.com/hzwer/Practical-RIFE.git "$TMP_RIFE"; then
        echo "[fix-rife] ERROR: Failed to clone Practical-RIFE repo"
        echo "[fix-rife] Check your internet connection and try again"
        exit 1
    fi
    
    # Copy model directory
    if [ -d "$TMP_RIFE/model" ]; then
        mkdir -p "$TRAIN_LOG"
        cp -r "$TMP_RIFE/model" "$TRAIN_LOG/"
        echo "[fix-rife] ✓ model directory installed"
    else
        echo "[fix-rife] ERROR: model directory not found in cloned repo"
        rm -rf "$TMP_RIFE"
        exit 1
    fi
    
    # Cleanup
    rm -rf "$TMP_RIFE"
    echo "[fix-rife] ✓ RIFE model files installed successfully"
else
    echo "[fix-rife] model directory already exists — OK"
fi

# Verify critical files exist
REQUIRED_FILES=(
    "$TRAIN_LOG/model/warplayer.py"
    "$TRAIN_LOG/model/loss.py"
    "$TRAIN_LOG/RIFE_HDv3.py"
    "$TRAIN_LOG/IFNet_HDv3.py"
)

MISSING=0
for file in "${REQUIRED_FILES[@]}"; do
    if [ ! -f "$file" ]; then
        echo "[fix-rife] ERROR: Missing required file: $file"
        MISSING=1
    fi
done

if [ "$MISSING" -eq 1 ]; then
    echo "[fix-rife] Some files are still missing. Run setup.sh for a complete reinstall."
    exit 1
fi

echo "[fix-rife] ✓ All RIFE files present and OK"
echo "[fix-rife] You can now run: bash run.sh -picgen -novidgen"
