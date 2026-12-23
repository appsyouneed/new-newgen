#!/bin/bash
# Launch app.py using the isolated app venv, from the folder this script is in.
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_VENV="$APP_DIR/.app-venv"
cd "$APP_DIR"
unset PYTHONPATH            # /etc/profile.d/python-shared.sh would shadow venv packages
export PYTHONNOUSERSITE=1   # ignore ~/.local/lib/python*/site-packages
unset LD_LIBRARY_PATH       # torch uses the CUDA/cuDNN libs bundled in the venv
[ -d /usr/local/cuda-12.8 ] && { export CUDA_HOME=/usr/local/cuda-12.8; export PATH="$CUDA_HOME/bin:$PATH"; }
exec "$APP_VENV/bin/python" app.py "$@"
