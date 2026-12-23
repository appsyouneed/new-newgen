dev@ubuntu:/media/dev/Storage 2/system/generators/newgen$ ssh root@159.48.242.15 -p20002
root@159.48.242.15's password: 
Welcome to Ubuntu 22.04.5 LTS (GNU/Linux 7.3.1-sp1 x86_64)

 * Documentation:  https://help.ubuntu.com
 * Management:     https://landscape.canonical.com
 * Support:        https://ubuntu.com/pro

This system has been minimized by removing packages and content that are
not required on a system that users do not log into.

To restore this content, you can run the 'unminimize' command.
Last login: Mon Nov 16 17:16:13 2026 from 71.161.232.157
root@lush-groundhog:~# echo "=== VPS PYTHON & SYSTEM INFO ==="
python3 --version
which python3
echo ""

echo "=== VPS SYSTEM TORCH/TORCHVISION/TORCHAUDIO ==="
python3 -c "import torch; print('torch:', torch.__version__); import torchvision; print('torchvision:', torchvision.__version__); import torchaudio; print('torchaudio:', torchaudio.__version__)" 2>&1

echo ""
echo "=== VPS /opt/python-shared GRADIO STACK ==="
python3 << 'ENDPYTHON'
import sys
sys.path.insert(0, '/opt/python-shared')
try:
    import gradio
    print(f'gradio: {gradio.__version__}')
except Exception as e:
    print(f'gradio ERROR: {e}')
try:
    import starlette
    print(f'starlette: {starlette.__version__}')
except Exception as e:
qs /opt/python-shared | grep -E "\.dist-info$" | sed 's/-[0-9].*//' | sort | uni
=== VPS PYTHON & SYSTEM INFO ===
Python 3.12.10
/usr/bin/python3

=== VPS SYSTEM TORCH/TORCHVISION/TORCHAUDIO ===
torch: 2.8.0.dev20250526+cu128
torchvision: 0.22.0.dev20250526+cu128
torchaudio: 2.6.0.dev20250526+cu128

=== VPS /opt/python-shared GRADIO STACK ===
gradio ERROR: No module named 'gradio'
starlette ERROR: No module named 'starlette'
fastapi ERROR: No module named 'fastapi'
uvicorn ERROR: No module named 'uvicorn'
pydantic ERROR: No module named 'pydantic'
transformers: 4.52.3
diffusers: 0.33.1

=== VPS APP VENV (.app-venv) ALL PACKAGES ===
ImageIO==2.38.2
Jinja2==3.1.4
MarkupSafe==2.1.5
PyMatting==1.1.16
PyYAML==6.0.2
Pygments==2.21.0
accelerate==1.7.0
aiofiles==23.2.1
annotated-doc==0.0.6
annotated-types==0.8.0
anyio==4.16.0
attrs==26.1.0
av==19.0.2
certifi==2025.4.26
cffi==2.1.1
charset-normalizer==3.4.2
click==8.5.1
contourpy==1.4.0
cryptography==50.0.2
cycler==0.12.1
diffusers==0.37.1
fastapi==0.112.4
ffmpy==1.0.0
filelock==3.16.1
flatbuffers==25.12.19
fonttools==4.68.0
fsspec==2024.10.0
ftfy==6.3.1
gradio==4.43.0
gradio_client==1.3.0
h11==0.16.0
hf-xet==1.8.0
httpcore==1.0.9
httpx==0.28.1
huggingface_hub==0.36.2
idna==3.10
imageio-ffmpeg==0.8.1
importlib_metadata==10.2.0
importlib_resources==6.5.2
jsonschema-specifications==2025.9.1
jsonschema==4.26.0
kiwisolver==1.5.1
lazy-importer==0.1.0
lazy-loader==0.6
llvmlite==0.50.0
markdown-it-py==4.3.0
matplotlib==3.11.2
mdurl==0.1.2
mmpose==1.3.2
mpmath==1.3.0
networkx==3.4.2
numba==0.68.1
numpy==2.1.3
nvidia-cublas-cu12==12.8.4.1
nvidia-cuda-cupti-cu12==12.8.90
nvidia-cuda-nvrtc-cu12==12.8.93
nvidia-cuda-runtime-cu12==12.8.90
nvidia-cudnn-cu12==9.8.0.87
nvidia-cufft-cu12==11.3.3.83
nvidia-cufile-cu12==1.13.1.3
nvidia-curand-cu12==10.3.9.90
nvidia-cusolver-cu12==11.7.3.90
nvidia-cusparse-cu12==12.5.8.93
nvidia-cusparselt-cu12==0.6.3
nvidia-nccl-cu12==2.26.5
nvidia-nvjitlink-cu12==12.8.93
nvidia-nvtx-cu12==12.8.90
onnxruntime-gpu==1.32.0
opencv-python==4.14.0.94
orjson==3.13.0
packaging==25.0
pandas==2.3.3
peft==0.21.3
pillow==13.0.0
platformdirs==4.14.5
pooch==1.9.0
protobuf==7.36.2
psutil==7.0.0
pyOpenSSL==26.4.0
pycocotools==2.0.11
pycparser==3.12
pydantic==2.9.2
pydantic_core==2.23.4
pydub==0.25.1
pyparsing==3.3.3
python-dateutil==4.0.0
python-multipart==0.0.34
pytorch-triton==3.3.1+gitc8757738
pytz==2026.6
referencing==0.37.0
regex==2024.11.6
rembg==2.0.87
requests==2.32.3
rich==15.0.0
rpds-py==2026.9.1
ruff==0.17.5
safetensors==0.5.3
sageattention==1.0.6
scikit-image==0.26.0
scipy==1.18.1
semantic-version==2.10.0
sentencepiece==0.2.3
setuptools==70.2.0
shellingham==1.5.4
starlette==0.38.6
sympy==1.13.3
tifffile==2026.11.12
tokenizers==0.21.1
tomlkit==0.12.0
torch==2.8.0.dev20250526+cu128
torchaudio==2.6.0.dev20250526+cu128
torchcodec==0.17.0
torchvision==0.22.0.dev20250526+cu128
tqdm==4.67.1
transformers==4.55.4
typer==0.29.1
typing_extensions==4.16.0
tzdata==2026.6
urllib3==2.4.0
uvicorn==0.54.0
wcwidth==0.9.4
websockets==12.0
zipp==4.1.2

=== VPS /opt/python-shared ALL PACKAGES ===
ls: cannot access '/opt/python-shared': No such file or directory
root@lush-groundhog:~# 
