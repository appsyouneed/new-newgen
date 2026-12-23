#!/bin/bash
set -e

echo "=== Nuking all PyTorch installations ==="

# Works for any python3.x (22.04 = 3.10, 24.04 = 3.12, newer = 3.13+).
SUDO=""
if [ "$EUID" -ne 0 ]; then SUDO="sudo"; fi

shopt -s nullglob
for d in ~/.local/lib/python3*/site-packages /usr/local/lib/python3*/dist-packages /usr/local/lib/python3*/site-packages /opt/python-shared; do
    [ -d "$d" ] || continue
    echo "  cleaning $d"
    $SUDO rm -rf "$d"/torch* "$d"/nvidia-* "$d"/nvidia_* "$d"/triton*
done
shopt -u nullglob

# Clean pip cache
pip3 cache purge || true

echo "=== All PyTorch traces removed ==="
echo ""
echo "Now install fresh with setup.sh (it builds an isolated venv with pinned torch)."
