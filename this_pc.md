dev@ubuntu:/media/dev/Storage 2/system/generators/newgen$ # Check system Python
python3 -c "import sys; print('Python:', sys.version)"

# Check globally installed (if any)
python3 -c "import torch, torchvision, torchaudio; print('torch:', torch.__version__); print('torchvision:', torchvision.__version__); print('torchaudio:', torchaudio.__version__)" 2>/dev/null || echo "torch not in system Python"

# Check the local venv
if [ -f "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" ]; then
  echo "=== LOCAL .venv ===";
  "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" freeze | grep -E "gradio|starlette|fastapi|uvicorn|pydantic|transformers|diffusers|huggingface-hub|torch|torchvision" | sort
fi
Python: 3.12.3 (main, Aug 31 2026, 10:18:26) [GCC 13.3.0]
torch: 2.5.1+cu118
torchvision: 0.20.1+cu118
torchaudio: 2.5.1+cu118
dev@ubuntu:/media/dev/Storage 2/system/generators/newgen$ python3 -c "import sys; print('Python:', sys.version)"
if [ -f "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" ]; then echo "=== LOCAL .venv ==="; "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" freeze | grep -E "gradio|starlette|fastapi|uvicorn|pydantic|transformers|diffusers|huggingface-hub|torch|torchvision" | sort; fi
Python: 3.12.3 (main, Aug 31 2026, 10:18:26) [GCC 13.3.0]
dev@ubuntu:/media/dev/Storage 2/system/generators/newgen$ echo "=== THIS PC PYTHON & SYSTEM INFO ==="
python3 --version
which python3
echo ""

echo "=== THIS PC SYSTEM PYTHON TORCH/TORCHVISION/TORCHAUDIO ==="
python3 -c "import torch; print('torch:', torch.__version__); import torchvision; print('torchvision:', torchvision.__version__); import torchaudio; print('torchaudio:', torchaudio.__version__)" 2>&1 || echo "Not installed in system Python" 

echo ""
echo "=== THIS PC LOCAL .venv ALL PACKAGES ==="
if [ -f "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" ]; then
    "/media/dev/Storage 2/system/generators/newgen/.venv/bin/pip" freeze 2>&1 | sort
else
    echo "No .venv found"
fi

echo ""
echo "=== THIS PC /opt/python-shared (if exists) ==="
if [ -d /opt/python-shared ]; then
fi  echo "No /opt/python-shared"rsion__}')')pydantic
=== THIS PC PYTHON & SYSTEM INFO ===
Python 3.12.3
/usr/bin/python3

=== THIS PC SYSTEM PYTHON TORCH/TORCHVISION/TORCHAUDIO ===
torch: 2.5.1+cu118
torchvision: 0.20.1+cu118
torchaudio: 2.5.1+cu118

=== THIS PC LOCAL .venv ALL PACKAGES ===
No .venv found

=== THIS PC /opt/python-shared (if exists) ===
/opt/python-shared/fastapi/applications.py:18: StarletteDeprecationWarning: 'HTTP_422_UNPROCESSABLE_ENTITY' is deprecated. Use 'HTTP_422_UNPROCESSABLE_CONTENT' instead.
  from fastapi.exception_handlers import (
/opt/python-shared/fastapi/applications.py:30: StarletteDeprecationWarning: 'HTTP_422_UNPROCESSABLE_ENTITY' is deprecated. Use 'HTTP_422_UNPROCESSABLE_CONTENT' instead.
  from fastapi.openapi.utils import get_openapi
gradio: 4.43.0
starlette: 1.8.0
fastapi: 0.112.4
uvicorn: 0.54.0
pydantic: 2.9.2
dev@ubuntu:/media/dev/Storage 2/system/generators/newgen$ 
