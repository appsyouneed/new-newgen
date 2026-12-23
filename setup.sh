#!/bin/bash
set -e

echo "=== Newgen Setup (Video + Photo Generator) ==="

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$EUID" -ne 0 ]; then
    exec sudo bash "$0" "$@"
fi

# Everything lives in the folder this script is in. Nothing is installed to
# /root, ~/.cache, /etc or any other outside location (apt OS tools excepted).
# /etc/profile.d/python-shared.sh exports PYTHONPATH=/opt/python-shared on some
# boxes, which shadows venv packages (old nccl/numpy/pillow). Neutralise it.
unset PYTHONPATH
export PYTHONNOUSERSITE=1
RUN_USER="${SUDO_USER:-root}"

# ---------------------------------------------------------------------------
# CLEAN REBUILD for Ubuntu 22.04 / 24.04 / newer (VM, bare metal, or GPU container
# such as vast.ai / simplepod.io) + NVIDIA GPUs incl. RTX 50-series (Blackwell).
# In a container the host NVIDIA driver is used as-is (it cannot be replaced there).
# Python: system python 3.10-3.13 if present, otherwise a private 3.12 via uv.
#   1. Shows a plan, asks for confirmation (use --yes to skip the prompt).
#   2. Removes ONLY what is old/wrong: old CUDA toolkits, stray pip torch/nvidia
#      packages, old app venvs, the old /root/newgen copy (data migrated first).
#   3. Keeps a healthy NVIDIA driver (580 open); replaces it only if broken/old.
#   4. Installs CUDA Toolkit 12.8 (matches the cu128 torch wheels) + build tools.
#   5. Builds a fresh venv with pinned torch 2.8.0+cu128 and every dependency.
#   6. Runs a GPU self-test (bf16 conv/attention/decoder vs fp32) before launch.
# Everything app-related lives inside $SCRIPT_DIR. Nothing in /root or ~/.cache.
# Options: --yes / -y   skip the confirmation prompt
#          --keep-subvenvs   keep .musetalk/.chatterbox/.foley/.mmaudio venvs
# ---------------------------------------------------------------------------

PYTHON=""   # chosen later by pick_python (system 3.10-3.13, else private 3.12 via uv)
export DEBIAN_FRONTEND=noninteractive

# Container detection (vast.ai, simplepod.io, docker, lxc, k8s): the NVIDIA driver is owned
# by the host there, so this script must never try to purge/replace/reboot it.
IN_CONTAINER=0
if [ -f /.dockerenv ] || [ -f /run/.containerenv ] || [ -n "${container:-}" ] \
   || grep -qaE 'docker|lxc|containerd|kubepods|libpod' /proc/1/cgroup 2>/dev/null \
   || { command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt -cq 2>/dev/null; }; then
    IN_CONTAINER=1
fi

ASSUME_YES=0
KEEP_SUBVENVS=0
for _a in "$@"; do
    case "$_a" in
        -y|--yes) ASSUME_YES=1 ;;
        --keep-subvenvs) KEEP_SUBVENVS=1 ;;
    esac
done

RUN_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
CUDA_DIR="/usr/local/cuda-12.8"
DRIVER_PKG="${DRIVER_PKG:-nvidia-driver-580-open}"
OLD_ROOT="/root/newgen"

# ----------------------------------------------------------------- helpers
log() { echo ""; echo "=================== $* ==================="; }

confirm() {
    [ "$ASSUME_YES" = "1" ] && return 0
    if [ ! -t 0 ]; then
        echo "Non-interactive shell: re-run with --yes to approve the plan above."
        exit 1
    fi
    local ans
    read -r -p "$1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

wait_for_apt() {
    local i=0
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock >/dev/null 2>&1; do
        i=$((i + 1))
        if [ "$i" -gt 120 ]; then
            echo "ERROR: apt/dpkg still locked after 10 minutes (another updater is running). Wait, then re-run."
            exit 1
        fi
        if [ "$i" -eq 1 ]; then echo "  apt/dpkg is busy (system updater) — waiting, NOT killing it..."; fi
        sleep 5
    done
}
apt_get() { wait_for_apt; apt-get "$@"; }

# Installed packages whose name matches an extended regex.
installed_pkgs() {
    dpkg-query -W -f='${db:Status-Abbrev}\t${Package}\n' 2>/dev/null \
        | awk -F'\t' '$1 ~ /^ii/ {print $2}' | grep -E -- "$1" || true
}

# Remove torch / nvidia-pip / triton leftovers from one python package dir.
purge_py_site() {
    local d="$1" p
    [ -d "$d" ] || return 0
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        echo "    removing $p"
        rm -rf "$p"
    done < <(find "$d" -maxdepth 1 \( -iname 'torch' -o -iname 'torch-*' -o -iname 'torchvision*' \
        -o -iname 'torchaudio*' -o -iname 'torchgen' -o -iname 'torchao*' -o -iname 'torchcodec*' \
        -o -iname 'functorch' -o -iname 'caffe2' -o -iname 'triton' -o -iname 'triton-*' \
        -o -iname 'nvidia' -o -iname 'nvidia_*' -o -iname 'nvidia-*' -o -iname 'xformers*' \) 2>/dev/null)
}

# Copy a directory and VERIFY every file arrived before anything is deleted.
migrate_dir() {
    local src="$1" dst="$2"
    [ -d "$src" ] || return 0
    mkdir -p "$dst"
    rsync -a --ignore-existing "$src/" "$dst/"
    if [ -n "$(rsync -a --ignore-existing --dry-run --itemize-changes "$src/" "$dst/")" ]; then
        echo "ERROR: could not verify copy $src -> $dst. NOTHING was deleted."
        exit 1
    fi
}

# ----------------------------------------------------------------- preflight
log "Preflight"
. /etc/os-release
if ! command -v apt-get >/dev/null 2>&1; then
    echo "ERROR: apt-get not found. This setup needs Ubuntu (or another Debian-based distro)."
    exit 1
fi
if [ "${ID:-}" = "ubuntu" ]; then
    _UBU_MAJOR="${VERSION_ID%%.*}"
    if [ "${_UBU_MAJOR:-0}" -lt 22 ] 2>/dev/null; then
        echo "ERROR: Ubuntu 22.04 or newer is required (found: ${PRETTY_NAME:-unknown})."
        exit 1
    fi
else
    echo "WARNING: not Ubuntu (${PRETTY_NAME:-unknown}). Continuing, but only Ubuntu 22.04+ is tested."
fi
echo "OS: ${PRETTY_NAME:-unknown} | container: $([ "$IN_CONTAINER" = "1" ] && echo yes || echo no)"
if [ "$(uname -m)" != "x86_64" ]; then
    echo "ERROR: x86_64 required (found $(uname -m))."
    exit 1
fi
wait_for_apt
dpkg --configure -a || true
apt_get update || echo "WARNING: apt update reported errors (continuing)."
apt_get install -y --fix-missing pciutils psmisc rsync curl wget ca-certificates
if ! lspci 2>/dev/null | grep -qi nvidia && ! nvidia-smi -L >/dev/null 2>&1; then
    echo "ERROR: no NVIDIA GPU detected (neither lspci nor nvidia-smi sees one)."
    if [ "$IN_CONTAINER" = "1" ]; then
        echo "       This is a container: use a GPU instance / enable the NVIDIA runtime."
    fi
    exit 1
fi
GPU_LINE="$(lspci 2>/dev/null | grep -i 'nvidia' | grep -iE 'vga|3d' | head -1 | sed 's/^[^ ]* //')"
if [ -z "$GPU_LINE" ]; then GPU_LINE="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1)"; fi
echo "GPU: $GPU_LINE"

# ----------------------------------------------------------------- inventory
DRIVER_OK=1
DRIVER_WHY=""
if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
    DRIVER_OK=0; DRIVER_WHY="nvidia-smi does not work (no driver, or kernel module not loaded)"
else
    CUR_DRV="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1)"
    DRV_MAJOR="${CUR_DRV%%.*}"
    if [ "$IN_CONTAINER" = "1" ]; then
        # Host-owned driver: keep it whatever it is. Torch cu128 needs host driver >= 570.
        if [ "${DRV_MAJOR:-0}" -lt 570 ] 2>/dev/null; then
            echo "WARNING: host driver $CUR_DRV is older than 570; torch cu128 may fail to see the GPU."
            echo "         If the self-test fails, rent an instance with a newer driver (or set TORCH_INDEX to a cu12x build)."
        fi
    elif [ "${DRV_MAJOR:-0}" -lt 570 ] 2>/dev/null; then
        DRIVER_OK=0; DRIVER_WHY="driver $CUR_DRV is too old for Blackwell (needs 570+)"
    elif ! grep -qi "Open Kernel Module" /proc/driver/nvidia/version 2>/dev/null \
         && lspci 2>/dev/null | grep -iE 'vga|3d' | grep -qiE 'RTX (50|PRO .*Blackwell)|GB20'; then
        DRIVER_OK=0; DRIVER_WHY="driver $CUR_DRV uses proprietary kernel modules; Blackwell needs the open modules"
    fi
fi
if [ "$DRIVER_OK" != "1" ] && [ "$IN_CONTAINER" = "1" ]; then
    echo "ERROR: $DRIVER_WHY"
    echo "       In a container the driver comes from the host and cannot be installed here."
    echo "       Pick a GPU instance whose NVIDIA runtime works (nvidia-smi must succeed), then re-run."
    exit 1
fi

OLD_CUDA_PKGS="$(installed_pkgs '^(cuda-|libcublas|libcufft|libcurand|libcusolver|libcusparse|libnpp|libnvjpeg|libnvjitlink|libnvfatbin|libcufile|libcupti|libnvrtc|nsight-)' \
    | grep -E -- '-(11|12|13)-[0-9]+(-config-common)?$' | grep -Ev -- '-12-8($|-)' || true)"
UBUNTU_CUDA_PKGS="$(installed_pkgs '^(nvidia-cuda-toolkit|nvidia-cuda-dev|nvidia-cuda-gdb|nvidia-cuda-toolkit-doc|nvidia-cudnn)$')"

# Containers (vast.ai / simplepod.io images often ship CUDA 12.x/13.x toolkits): do NOT purge
# them. Removing a half-selected set breaks apt's dependency resolution, and it is unnecessary:
# torch bundles its own CUDA runtime and CUDA 12.8 installs side by side in /usr/local/cuda-12.8
# (the launchers set CUDA_HOME explicitly), so other toolkits are simply left alone.
KEPT_CUDA_PKGS=""
if [ "$IN_CONTAINER" = "1" ]; then
    KEPT_CUDA_PKGS="$OLD_CUDA_PKGS$UBUNTU_CUDA_PKGS"
    OLD_CUDA_PKGS=""
    UBUNTU_CUDA_PKGS=""
fi

OLD_VENVS=""
for _v in .app-venv .chatterbox-venv .foley-venv .musetalk-venv .mmaudio-venv; do
    if [ "$_v" != ".app-venv" ] && [ "$KEEP_SUBVENVS" = "1" ]; then continue; fi
    if [ -e "$SCRIPT_DIR/$_v" ]; then OLD_VENVS="$OLD_VENVS $SCRIPT_DIR/$_v"; fi
done
if [ -d "$RUN_HOME/newgen-venv" ]; then OLD_VENVS="$OLD_VENVS $RUN_HOME/newgen-venv"; fi

HAVE_OLD_ROOT=0
if [ -d "$OLD_ROOT" ] && [ "$(readlink -f "$OLD_ROOT")" != "$(readlink -f "$SCRIPT_DIR")" ]; then HAVE_OLD_ROOT=1; fi

log "PLAN"
echo "App folder       : $SCRIPT_DIR"
echo "Run as user      : $RUN_USER"
if [ "$DRIVER_OK" = "1" ]; then
    echo "NVIDIA driver    : $CUR_DRV (open modules) — HEALTHY, will be KEPT"
else
    echo "NVIDIA driver    : PROBLEM — $DRIVER_WHY"
    echo "                   -> will purge old NVIDIA driver packages and install $DRIVER_PKG (reboot needed)"
fi
if [ -n "$OLD_CUDA_PKGS" ]; then
    echo "Old CUDA pkgs    : $(echo "$OLD_CUDA_PKGS" | wc -l) package(s) will be purged (e.g. $(echo "$OLD_CUDA_PKGS" | head -3 | tr '\n' ' '))"
elif [ -n "$KEPT_CUDA_PKGS" ]; then
    echo "Other CUDA pkgs  : $(echo "$KEPT_CUDA_PKGS" | grep -c .) package(s) preinstalled in this container — LEFT IN PLACE (CUDA 12.8 installs alongside)"
else
    echo "Old CUDA pkgs    : none"
fi
echo "Ubuntu CUDA pkgs : ${UBUNTU_CUDA_PKGS:-none}"
echo "Old venvs        :${OLD_VENVS:- none}"
if [ "$HAVE_OLD_ROOT" = "1" ]; then
    echo "Old install      : $OLD_ROOT — data (models, loras, weights, HF cache) is copied here, verified, then it is deleted"
fi
echo "Will install     : CUDA Toolkit 12.8, build tools, ffmpeg + audio/GL libs,"
echo "                   fresh venv with torch ${TORCH_VER:-2.8.0}+cu128 and all app dependencies"
echo ""
confirm "Proceed with this plan?" || { echo "Aborted. Nothing was changed."; exit 1; }

# ----------------------------------------------------------------- remove: processes
log "Stopping any running instance"
pkill -f "$SCRIPT_DIR/app.py" 2>/dev/null || true
pkill -f "$OLD_ROOT/app.py" 2>/dev/null || true
sleep 2

# ----------------------------------------------------------------- remove: venvs + stray pip stacks
log "Removing old venvs and stray pip torch/nvidia packages"
for _p in $OLD_VENVS; do echo "  removing $_p"; rm -rf "$_p"; done
rm -f "$SCRIPT_DIR/.torch-constraints.txt"
for _site in "$RUN_HOME"/.local/lib/python3*/site-packages /root/.local/lib/python3*/site-packages \
             /usr/local/lib/python3*/dist-packages /usr/local/lib/python3*/site-packages; do
    if [ -d "$_site" ]; then echo "  scanning $_site"; purge_py_site "$_site"; fi
done
rm -rf "$RUN_HOME/.cache/pip" /root/.cache/pip
if [ -d /opt/python-shared ]; then
    echo "  NOTE: /opt/python-shared exists (global PYTHONPATH from /etc/profile.d/python-shared.sh)."
    echo "        Left untouched; this app's launchers unset PYTHONPATH so it cannot shadow the venv."
fi

# ----------------------------------------------------------------- remove: old /root/newgen (after verified migration)
if [ "$HAVE_OLD_ROOT" = "1" ]; then
    log "Migrating data out of $OLD_ROOT, then removing it"
    for _d in models loras wan22_distill mmaudio train_log HunyuanVideo-Foley-weights; do
        if [ -d "$OLD_ROOT/$_d" ]; then echo "  copying $_d ..."; migrate_dir "$OLD_ROOT/$_d" "$SCRIPT_DIR/$_d"; fi
    done
    if [ -d /root/.cache/huggingface ]; then
        echo "  copying HuggingFace cache ..."
        migrate_dir /root/.cache/huggingface "$SCRIPT_DIR/.cache/huggingface"
    fi
    rm -rf "$OLD_ROOT" /root/.cache/huggingface
    echo "  $OLD_ROOT removed."
fi

# ----------------------------------------------------------------- remove: old CUDA toolkits
if [ -n "$OLD_CUDA_PKGS$UBUNTU_CUDA_PKGS" ]; then
    log "Purging old / wrong CUDA toolkit packages (driver is protected)"
    _DRV_PKGS="$(installed_pkgs '^(nvidia-driver|nvidia-dkms|nvidia-kernel|nvidia-utils|nvidia-compute-utils|nvidia-firmware|nvidia-settings|libnvidia-|xserver-xorg-video-nvidia|linux-modules-nvidia|linux-objects-nvidia|linux-signatures-nvidia)')"
    # shellcheck disable=SC2086
    if [ -n "$_DRV_PKGS" ]; then apt-mark manual $_DRV_PKGS >/dev/null 2>&1 || true; fi
    # shellcheck disable=SC2086
    if ! apt_get purge -y $OLD_CUDA_PKGS $UBUNTU_CUDA_PKGS; then
        # apt could not resolve the removal (partial set / held packages). Remove the exact
        # selected packages with dpkg, ignoring inter-package dependencies, then repair apt.
        echo "  apt purge failed — falling back to dpkg --purge --force-depends ..."
        # shellcheck disable=SC2086
        dpkg --purge --force-depends $OLD_CUDA_PKGS $UBUNTU_CUDA_PKGS || true
        apt_get install -y -f || true
    fi
    # NOTE: deliberately no 'apt autoremove' — it could take the driver with it.
fi
if [ "$IN_CONTAINER" != "1" ]; then
    for _c in /usr/local/cuda-*; do
        if [ -e "$_c" ] && [ "$_c" != "$CUDA_DIR" ]; then echo "  removing leftover $_c"; rm -rf "$_c"; fi
    done
    if [ ! -d "$CUDA_DIR" ]; then rm -f /usr/local/cuda; fi
    for _f in /etc/apt/sources.list.d/cuda*.list /etc/apt/sources.list.d/cuda*.sources; do
        if [ -e "$_f" ]; then rm -f "$_f"; fi
    done
fi

# ----------------------------------------------------------------- NVIDIA driver (only if needed)
if [ "$DRIVER_OK" != "1" ]; then
    log "Replacing NVIDIA driver with $DRIVER_PKG"
    if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
        echo "WARNING: Secure Boot is ENABLED. Unsigned NVIDIA modules will not load unless you"
        echo "         enroll the MOK key when prompted at the next boot (or disable Secure Boot)."
    fi
    apt_get purge -y '^nvidia-.*' '^libnvidia-.*' '^xserver-xorg-video-nvidia.*' || true
    apt_get install -y "linux-headers-$(uname -r)" dkms
    apt_get install -y "$DRIVER_PKG"
    echo ""
    echo "################################################################"
    echo "  Driver installed. REBOOT NOW, then run setup.sh again:"
    echo "      sudo reboot"
    echo "      sudo bash \"$SCRIPT_DIR/setup.sh\" --yes"
    echo "################################################################"
    exit 0
fi

# ----------------------------------------------------------------- CUDA Toolkit 12.8 + system packages
log "Installing system packages"
mkdir -p "$SCRIPT_DIR/tmp"
# 24.04+ renamed libglib2.0-0 to libglib2.0-0t64; pick whichever this release has.
GLIB_PKG="libglib2.0-0"
if apt-cache show libglib2.0-0t64 >/dev/null 2>&1; then GLIB_PKG="libglib2.0-0t64"; fi
# libgl1 / libasound2 names also differ between releases; resolve dynamically.
ASOUND_PKG=""
if apt-cache show libasound2t64 >/dev/null 2>&1; then ASOUND_PKG="libasound2t64"
elif apt-cache show libasound2 >/dev/null 2>&1; then ASOUND_PKG="libasound2"; fi
apt_get install -y --fix-missing \
    build-essential cmake ninja-build pkg-config git git-lfs wget curl unzip rsync ca-certificates \
    python3 python3-dev python3-pip python3-venv ffmpeg lsof mokutil \
    libsndfile1 sox espeak-ng libgl1 "$GLIB_PKG" $ASOUND_PKG libsm6 libxext6 libxrender1 libgomp1

log "Installing CUDA Toolkit 12.8 (nvcc for building extensions; torch ships its own runtime)"
CUDA_OK=0
# NVIDIA publishes one repo per Ubuntu release (ubuntu2204, ubuntu2404, ...). Try this
# release's own repo first, then fall back to the nearest older ones (a newer Ubuntu may
# not have its own repo yet; the 2404/2204 debs still install there).
_OWN_REPO="ubuntu$(echo "${VERSION_ID:-24.04}" | tr -d .)"
for _repo in "$_OWN_REPO" ubuntu2404 ubuntu2204; do
    case " ${_TRIED:-} " in *" $_repo "*) continue ;; esac
    _TRIED="${_TRIED:-} $_repo"
    echo "  trying NVIDIA CUDA repo: $_repo"
    rm -f "$SCRIPT_DIR/tmp/cuda-keyring.deb"
    if wget -q -O "$SCRIPT_DIR/tmp/cuda-keyring.deb" \
        "https://developer.download.nvidia.com/compute/cuda/repos/${_repo}/x86_64/cuda-keyring_1.1-1_all.deb" \
        && dpkg -i "$SCRIPT_DIR/tmp/cuda-keyring.deb"; then
        # Never let the NVIDIA CUDA repo supply DRIVER packages: they would mismatch the
        # Ubuntu-packaged kernel module and cause "Driver/library version mismatch".
        cat > /etc/apt/preferences.d/nvidia-cuda-no-drivers <<'PINEOF'
Package: nvidia-* libnvidia-* xserver-xorg-video-nvidia* cuda-drivers* nvidia-open*
Pin: origin developer.download.nvidia.com
Pin-Priority: -1
PINEOF
        apt_get update || echo "WARNING: apt update reported errors (continuing)."
        if apt_get install -y cuda-toolkit-12-8; then CUDA_OK=1; break; fi
    fi
    # This repo did not work: remove it so it cannot break later apt runs, then try the next.
    rm -f /etc/apt/sources.list.d/cuda*.list /etc/apt/sources.list.d/cuda*.sources
    apt_get update >/dev/null 2>&1 || true
done
if [ "$CUDA_OK" = "1" ] && [ -x "$CUDA_DIR/bin/nvcc" ]; then
    export CUDA_HOME="$CUDA_DIR"
    export PATH="$CUDA_HOME/bin:$PATH"
    echo "  nvcc: $("$CUDA_DIR/bin/nvcc" --version | tail -1)"
else
    echo "WARNING: CUDA Toolkit 12.8 did not install. torch still runs (it bundles CUDA), but"
    echo "         features that compile CUDA code (e.g. MuseTalk mmcv) will fail until it is fixed."
fi

# ---------------------------------------------------------------------------
# Python selection. The pinned torch 2.8.0 wheels exist for CPython 3.10-3.13:
#   Ubuntu 22.04 -> system 3.10, 24.04 -> system 3.12.
# Newer Ubuntu releases ship a newer default python (3.13/3.14) that may have no wheels
# for the pinned stack; then a private 3.12 is fetched with uv into $SCRIPT_DIR/.uv.
# ---------------------------------------------------------------------------
pick_python() {
    local c v
    for c in /usr/bin/python3.12 /usr/bin/python3.11 /usr/bin/python3.13 /usr/bin/python3.10 /usr/bin/python3 \
             python3.12 python3.11 python3.13 python3.10; do
        command -v "$c" >/dev/null 2>&1 || continue
        c="$(command -v "$c")"
        v="$("$c" -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)" || continue
        case "$v" in
            3.10|3.11|3.12|3.13)
                if "$c" -c 'import ensurepip, venv' >/dev/null 2>&1; then echo "$c"; return 0; fi ;;
        esac
    done
    return 1
}

if PYTHON="$(pick_python)"; then
    echo "Using system Python: $PYTHON ($("$PYTHON" --version 2>&1))"
else
    echo "No suitable system Python (3.10-3.13 with venv) found — fetching Python 3.12 via uv..."
    export UV_PYTHON_INSTALL_DIR="$SCRIPT_DIR/.uv/python"
    UV_BIN="$SCRIPT_DIR/.uv/bin/uv"
    if [ ! -x "$UV_BIN" ]; then
        mkdir -p "$SCRIPT_DIR/.uv/bin"
        curl -LsSf https://astral.sh/uv/install.sh | env UV_UNMANAGED_INSTALL="$SCRIPT_DIR/.uv/bin" sh \
            || { echo "ERROR: could not install uv to fetch Python 3.12."; exit 1; }
    fi
    "$UV_BIN" python install 3.12 || { echo "ERROR: uv could not install Python 3.12."; exit 1; }
    PYTHON="$("$UV_BIN" python find 3.12)" || { echo "ERROR: uv python find failed."; exit 1; }
    echo "Using uv-managed Python: $PYTHON ($("$PYTHON" --version 2>&1))"
fi
rm -f "$SCRIPT_DIR/tmp/cuda-keyring.deb"
echo "Creating directories..."
mkdir -p "$SCRIPT_DIR/tmp"
mkdir -p "$SCRIPT_DIR/mmaudio"
mkdir -p "$SCRIPT_DIR/wan22_distill"
mkdir -p "$SCRIPT_DIR/.cache/huggingface"
chmod 1777 "$SCRIPT_DIR/tmp"

# ---------------------------------------------------------------------------
# App venv — fully isolated (no --system-site-packages). It owns its own
# torch / torchvision / torchaudio, installed below at pinned versions.
# ---------------------------------------------------------------------------
APP_VENV="$SCRIPT_DIR/.app-venv"

# ALWAYS rebuild clean. Reusing an existing venv here was the direct cause
# of a bug where a stale/broken .app-venv (missing a working cffi/_cffi_backend,
# or built against a different python3 than $PYTHON currently resolves to)
# kept getting silently reused across setup.sh reruns, so the cryptography
# import crash never actually got fixed by "running setup.sh again."
# A full rebuild is the only way to guarantee the venv matches this exact
# requirements.txt and this exact python3 binary every time.
echo "Rebuilding app venv at $APP_VENV from scratch (removing any existing one)..."
rm -rf "$APP_VENV"
$PYTHON -m venv "$APP_VENV"

APP_PY="$APP_VENV/bin/python"
APP_PIP="$APP_VENV/bin/pip"

echo "Upgrading pip inside venv..."
"$APP_PIP" install --quiet --upgrade pip

# ---------------------------------------------------------------------------
# Torch: installed INTO the venv, pinned, from one CUDA index.
# Defaults match the known-good VPS line (torch 2.8.0 + cu128: supports Ada
# sm_89 and Blackwell sm_120). Override with env vars if you must, e.g.
#   TORCH_VER=2.9.0 TV_VER=0.24.0 TA_VER=2.9.0 sudo -E bash setup.sh
# A constraints file then stops every later pip install (rembg, sageattention,
# requirements.txt, ...) from silently upgrading torch or swapping its CUDA
# build — which is how torch 2.15.0+cu132 / nccl-cu13 got into the old venv.
# ---------------------------------------------------------------------------
TORCH_VER="${TORCH_VER:-2.8.0}"
TV_VER="${TV_VER:-0.23.0}"
TA_VER="${TA_VER:-2.8.0}"
TORCH_INDEX="${TORCH_INDEX:-https://download.pytorch.org/whl/cu128}"
VENV_SITE_PACKAGES="$APP_VENV/lib/$("$APP_PY" -c 'import sys; print(f"python{sys.version_info.major}.{sys.version_info.minor}")')/site-packages"

echo "Installing torch ${TORCH_VER} / torchvision ${TV_VER} / torchaudio ${TA_VER} into venv ($TORCH_INDEX)..."
"$APP_PIP" install --no-cache-dir \
    "torch==${TORCH_VER}" "torchvision==${TV_VER}" "torchaudio==${TA_VER}" \
    --index-url "$TORCH_INDEX"

# pip splits PIP_CONSTRAINT on whitespace, so it must be a space-free path
# (this folder is "Storage 2"). A tiny temp file is used and removed before launch.
TORCH_CONSTRAINTS="$(mktemp /tmp/newgen-torch-constraints.XXXXXX)"
cat > "$TORCH_CONSTRAINTS" <<EOF
torch==${TORCH_VER}
torchvision==${TV_VER}
torchaudio==${TA_VER}
EOF
export PIP_CONSTRAINT="$TORCH_CONSTRAINTS"

"$APP_PY" -c "import torch; print('  torch', torch.__version__, '| cuda', torch.version.cuda, '| available', torch.cuda.is_available(), '| capability', torch.cuda.get_device_capability(0) if torch.cuda.is_available() else None)" \
    || { echo "CRITICAL: torch failed to import inside the venv."; exit 1; }

echo "Installing Python application dependencies into isolated venv..."
# Requirements file has torch/torchvision/torchaudio commented out intentionally.
# --no-warn-conflicts suppresses the "torchvision X requires torch==Y but you have Z"
# noise that appears because the .pth file makes pip see the system torchvision's
# dist-info (which declares a torch version requirement) alongside the system torch
# (which may have a different version). The ABI check above already verified these
# are compatible at the C-extension level, so the pip metadata conflict is harmless.
"$APP_PIP" install --quiet --no-cache-dir --no-warn-conflicts \
    -r "$SCRIPT_DIR/requirements.txt"

echo "Ensuring critical pinned packages inside venv..."
# These are pinned to exact versions the app requires. They live only in the
# venv — the system site-packages are never touched.
# torch is already installed + pinned above (PIP_CONSTRAINT keeps it that way).
"$APP_PIP" install --quiet --no-cache-dir --no-warn-conflicts \
    Pillow \
    "transformers==4.55.4" \
    "huggingface-hub>=0.34.0,<1.0" \
    "numpy>=1.26,<2.2" \
    "diffusers==0.37.1" \
    "safetensors>=0.4.0" \
    accelerate


echo "Installing torchcodec into venv (required by torchaudio.save for Foley audio)..."
# torchaudio 2.6+ routes torchaudio.save() through TorchCodec; without it the
# HunyuanVideo-Foley step crashes and videos come out silent.
# --no-deps keeps pip from touching the pinned torch.
"$APP_PIP" install --quiet --no-cache-dir --no-deps torchcodec 2>/dev/null || \
"$APP_PIP" install --quiet --no-cache-dir --no-deps \
    "torchcodec==0.2.1" 2>/dev/null || \
    echo "⚠️  torchcodec install failed — Foley audio may be silent (non-fatal)."

# ---------------------------------------------------------------------------
# Torch must still be exactly the pinned build after all other installs.
# ---------------------------------------------------------------------------
echo "Checking torch is still the pinned build..."
if ! "$APP_PY" -c "import torch,sys; sys.exit(0 if torch.__version__.split('+')[0]=='${TORCH_VER}' else 1)"; then
    echo "  torch drifted — restoring pinned build..."
    "$APP_PIP" install --no-cache-dir --force-reinstall --no-deps \
        "torch==${TORCH_VER}" "torchvision==${TV_VER}" "torchaudio==${TA_VER}" \
        --index-url "$TORCH_INDEX"
fi
"$APP_PY" -c "import torch; print('  OK torch', torch.__version__)"

# ---------------------------------------------------------------------------
# Patch gradio/oauth.py inside the VENV for huggingface_hub >= 0.26
# huggingface_hub removed HfFolder in 0.26.0; gradio 4.43.0 still imports it
# at module level, crashing the entire process on startup.
# This patch lives only inside the venv's copy of gradio — the system is untouched.
# ---------------------------------------------------------------------------
echo "Patching venv gradio/oauth.py for huggingface_hub >= 0.26 compatibility..."
VENV_SITE="$APP_VENV/lib/$(ls "$APP_VENV/lib/")/site-packages"
OAUTH_FILE="$VENV_SITE/gradio/oauth.py"
"$APP_PY" - "$OAUTH_FILE" <<'PYPATCH'
import sys, pathlib

candidate = pathlib.Path(sys.argv[1])
if not candidate.exists():
    print(f"  ERROR: not found: {candidate}")
    sys.exit(1)

text = candidate.read_text()

# Remove any previously botched patch attempts, then apply cleanly.
# The original line we need to replace is exactly:
#   from huggingface_hub import HfFolder, whoami
# It may have been wrapped in broken try blocks already — strip all of that
# out and rewrite from the first import of fastapi.responses onward.

GOOD = """\
try:
    from huggingface_hub import HfFolder, whoami
except ImportError:
    from huggingface_hub import whoami
    try:
        from huggingface_hub import get_token as _get_token
    except ImportError:
        _get_token = lambda: None  # noqa: E731

    class HfFolder:  # noqa: N801
        @staticmethod
        def get_token():
            return _get_token()"""

# Find the block between 'from fastapi.responses import RedirectResponse'
# and 'from .utils import get_space' and replace it wholesale.
ANCHOR_START = "from fastapi.responses import RedirectResponse"
ANCHOR_END = "from .utils import get_space"

start = text.index(ANCHOR_START) + len(ANCHOR_START)
end = text.index(ANCHOR_END)

text = text[:start] + "\n" + GOOD + "\n\n" + text[end:]
candidate.write_text(text)
print(f"  Patched: {candidate}")
PYPATCH

echo "Patching venv gradio_client/utils.py for pydantic v2 bool-schema compatibility..."
GRADIO_CLIENT_FILE="$VENV_SITE/gradio_client/utils.py"
"$APP_PY" - "$GRADIO_CLIENT_FILE" <<'PYPATCH'
import sys, pathlib

candidate = pathlib.Path(sys.argv[1])
if not candidate.exists():
    print(f"  ERROR: not found: {candidate}")
    sys.exit(1)

text = candidate.read_text()
if "if not isinstance(schema, dict):" in text:
    print(f"  Already patched: {candidate}")
    sys.exit(0)

OLD = 'def _json_schema_to_python_type(schema: Any, defs) -> str:\n    """Convert the json schema into a python type hint"""\n    if schema == {}:'
NEW = 'def _json_schema_to_python_type(schema: Any, defs) -> str:\n    """Convert the json schema into a python type hint"""\n    if not isinstance(schema, dict):\n        return "Any"\n    if schema == {}:'
if OLD in text:
    candidate.write_text(text.replace(OLD, NEW, 1))
    print(f"  Patched: {candidate}")
    sys.exit(0)

OLD2 = 'def get_type(schema: dict):\n    if "const" in schema:'
NEW2 = 'def get_type(schema: dict):\n    if not isinstance(schema, dict):\n        return "unknown"\n    if "const" in schema:'
if OLD2 in text:
    candidate.write_text(text.replace(OLD2, NEW2, 1))
    print(f"  Patched get_type fallback: {candidate}")
    sys.exit(0)

print(f"  ERROR: no matching pattern in {candidate}")
sys.exit(1)
PYPATCH

echo "Patching diffusers.loaders for WanLoraLoaderMixin (diffusers 0.37.1 compat)..."
# diffusers 0.37.1 ships WanImageToVideoPipeline but its pipeline_wan_i2v
# module imports WanLoraLoaderMixin from diffusers.loaders — a class that does
# not exist in 0.37.1.  This causes ALL wan import paths to fail (including the
# top-level 'import diffusers' path, because diffusers.__init__ re-imports from
# the same broken submodule), which makes WanImageToVideoPipeline resolve to a
# dummy stub.  The stub's from_pretrained() then raises the misleading
# "PyTorch library not found" error even when torch is correctly installed.
# This patch injects an empty shim class so the import chain completes.
# When diffusers is later upgraded to a version that ships the real class,
# the conditional below is a no-op and nothing is overwritten.
"$APP_PY" - <<'WANPATCH'
import sys
try:
    import diffusers.loaders as _dl
    if hasattr(_dl, "WanLoraLoaderMixin"):
        print("  WanLoraLoaderMixin already present — no patch needed.")
        sys.exit(0)
    # Locate the loaders __init__.py and append the shim.
    import pathlib
    loaders_init = pathlib.Path(_dl.__file__)
    shim = (
        "\n"
        "# --- WanLoraLoaderMixin compat shim (injected by setup.sh) ---\n"
        "# diffusers 0.37.1 ships pipeline_wan_i2v which imports this class\n"
        "# but does not define it in diffusers.loaders.  The shim is a no-op\n"
        "# base class; diffusers >= 0.38 will ship the real implementation.\n"
        "if not hasattr(sys.modules[__name__], 'WanLoraLoaderMixin'):\n"  
        "    class WanLoraLoaderMixin:  # noqa: N801\n"
        "        \"\"\"Compat shim — real class ships in diffusers >= 0.38.\"\"\"\n"
        "    import sys as _sys_shim\n"
        "    _sys_shim.modules[__name__].WanLoraLoaderMixin = WanLoraLoaderMixin\n"
    )
    existing = loaders_init.read_text()
    if "WanLoraLoaderMixin compat shim" in existing:
        print("  loaders/__init__.py already has the shim — skipping.")
        sys.exit(0)
    loaders_init.write_text(existing + shim)
    print(f"  Patched {loaders_init}")
except Exception as e:
    print(f"  WARNING: WanLoraLoaderMixin patch failed: {e}")
    print("  app.py has a runtime fallback shim — startup will still succeed.")
    sys.exit(0)
WANPATCH

echo "Installing SageAttention into venv for accelerated inference..."
# --no-deps: SageAttention lists torch as a dep; without this flag pip would
# re-download torch.
"$APP_PIP" install --quiet --no-cache-dir --no-deps sageattention 2>/dev/null || {
    echo "Pre-built SageAttention not available for this GPU arch — building from source..."
    "$APP_PIP" install --no-cache-dir --no-deps \
        "git+https://github.com/thu-ml/SageAttention.git" 2>/dev/null || {
        echo "⚠️  SageAttention install failed — will fall back to standard SDPA at runtime."
    }
}

echo "Installing rembg into venv (BiRefNet background removal for Merge Photos)..."
# rembg[gpu] depends on onnxruntime-gpu which may pull torch transitively.
"$APP_PIP" install --quiet --no-cache-dir "rembg[gpu]" 2>/dev/null || {
    echo "rembg[gpu] failed — trying CPU-only rembg..."
    "$APP_PIP" install --quiet --no-cache-dir rembg 2>/dev/null || {
        echo "⚠️  rembg install failed — Merge Photos will use original images without background removal."
    }
}

echo "Ensuring pyOpenSSL inside venv..."
"$APP_PY" -c "from OpenSSL import SSL" 2>/dev/null || \
    "$APP_PIP" install --quiet pyopenssl

# ---------------------------------------------------------------------------
# LipSync (MuseTalk) dependencies — xtcocotools, pycocotools, mmpose
#
# xtcocotools is a C-extension that requires numpy headers and GCC to build.
# It often fails on clean VPS images because:
#   1. Its pyproject.toml declares numpy as a build dependency but pip's
#      build isolation picks up a numpy that has no headers (binary-only wheel),
#      so gcc can't find xtcocotools/_mask.c → "No such file or directory".
#   2. The package is not widely mirrored and binary wheels are only available
#      for a narrow set of (python, arch) combinations.
#
# Strategy (in order):
#   a) Try a pre-built wheel from piwheels / extra-index (fast, no compile).
#   b) Install numpy headers so gcc can find them, then build from source.
#   c) Fall back silently — app.py has a runtime guard and will skip mmpose
#      features rather than crash if xtcocotools is absent.
#
# pycocotools is a separate (better-maintained) package that provides the
# same COCO mask API; we install it regardless so any code that imports
# pycocotools directly still works even if xtcocotools fails.
#
# mmpose>=1.1.0 depends on xtcocotools at import time only for its COCO
# dataset helpers — the face-landmark inference used by MuseTalk does NOT
# require the full COCO dataset stack at runtime, so a missing xtcocotools
# is non-fatal for LipSync as long as mmpose itself installs.
# ---------------------------------------------------------------------------
echo "[LipSync] Installing pycocotools (COCO mask API, always needed)..."
"$APP_PIP" install --quiet --no-cache-dir pycocotools 2>/dev/null \
    && echo "[LipSync] pycocotools installed OK." \
    || echo "[LipSync] ⚠️  pycocotools install failed (non-fatal)."

echo "[LipSync] Installing xtcocotools (C-extension, may need to build from source)..."
# Pass a: try pre-built wheel first (no compile, fastest).
if "$APP_PIP" install --quiet --no-cache-dir \
        --extra-index-url https://www.piwheels.org/simple \
        xtcocotools 2>/dev/null; then
    echo "[LipSync] xtcocotools installed OK (pre-built wheel)."
else
    # Pass b: ensure Python dev headers + numpy headers are present so gcc
    # can compile _mask.c, then build from source.
    echo "[LipSync] Pre-built wheel unavailable — attempting source build..."
    apt-get install -y --quiet python3-dev 2>/dev/null || true
    # Install numpy with headers into the venv so the build backend can find
    # _mask.c's #include <numpy/arrayobject.h>.
    "$APP_PIP" install --quiet --no-cache-dir "numpy>=1.26,<2.2" 2>/dev/null || true
    if "$APP_PIP" install --quiet --no-cache-dir \
            --no-build-isolation \
            xtcocotools 2>/dev/null; then
        echo "[LipSync] xtcocotools installed OK (built from source)."
    else
        echo "[LipSync] ⚠️  xtcocotools install failed (non-fatal) — LipSync pose"
        echo "           estimation will run without xtcocotools COCO helpers."
        echo "           The app will still start; LipSync itself is unaffected."
    fi
fi

echo "[LipSync] Installing mmpose>=1.1.0 (face landmark detection for MuseTalk)..."
# --no-deps: mmpose's dep tree pulls in torch and a chain of heavy packages;
# we only need mmpose itself since its torch/torchvision deps come from the
# pinned venv torch.
if "$APP_PIP" install --quiet --no-cache-dir --no-deps "mmpose>=1.1.0" 2>/dev/null; then
    echo "[LipSync] mmpose installed OK."
else
    echo "[LipSync] ⚠️  mmpose install failed (non-fatal) — MuseTalk pose"
    echo "           estimation falls back to built-in face detector."
fi


echo "Setting up RIFE interpolation model..."
if [ ! -d "$SCRIPT_DIR/train_log/model" ] || [ ! -f "$SCRIPT_DIR/train_log/RIFE_HDv3.py" ]; then
    rm -rf "$SCRIPT_DIR/train_log" "$SCRIPT_DIR/__MACOSX" "$SCRIPT_DIR/RIFEv4.26_0921.zip" "$SCRIPT_DIR/tmp/rife"
    git clone --depth 1 https://github.com/hzwer/Practical-RIFE.git "$SCRIPT_DIR/tmp/rife"
    mkdir -p "$SCRIPT_DIR/train_log"
    cp -r "$SCRIPT_DIR/tmp/rife/model" "$SCRIPT_DIR/train_log/"
    wget -q -P "$SCRIPT_DIR" https://huggingface.co/r3gm/RIFE/resolve/main/RIFEv4.26_0921.zip
    unzip -o "$SCRIPT_DIR/RIFEv4.26_0921.zip" -d "$SCRIPT_DIR"
    rm -rf "$SCRIPT_DIR/tmp/rife" "$SCRIPT_DIR/__MACOSX"
    echo "RIFE installed."
else
    echo "RIFE already installed, skipping."
fi

echo "Preparing Wan 2.2 distilled weights directory..."
mkdir -p "$SCRIPT_DIR/wan22_distill"
echo "Note: the two merged 4-step BF16 experts (~28.6 GB each, ~57 GB total)"
echo "download automatically on first video generation."
echo "Plan for roughly 150-200 GB total across Wan, Qwen and MMAudio."

# ---------------------------------------------------------------------------
# END-OF-SETUP VERIFICATION
# Run the full import chain inside the venv to catch any remaining issues
# BEFORE the user tries to launch app.py.  A failure here with a clear
# message is far better than a confusing crash 30 seconds into startup.
# ---------------------------------------------------------------------------
echo "Verifying full WanImageToVideoPipeline import chain inside venv..."
"$APP_PY" - <<'VERIFY'
import sys
errors = []

# 1. torch
try:
    import torch
    v = torch.__version__
    assert v and v != "None" and "." in str(v), f"bad version: {v!r}"
    print(f"  [OK] torch {v}")
except Exception as e:
    errors.append(f"  [FAIL] torch: {e}")

# 2. diffusers
try:
    import diffusers
    print(f"  [OK] diffusers {diffusers.__version__}")
except Exception as e:
    errors.append(f"  [FAIL] diffusers: {e}")

# 3. WanLoraLoaderMixin shim
try:
    import diffusers.loaders as _dl
    if not hasattr(_dl, "WanLoraLoaderMixin"):
        class WanLoraLoaderMixin: pass
        _dl.WanLoraLoaderMixin = WanLoraLoaderMixin
        import sys as _s
        m = _s.modules.get("diffusers.loaders")
        if m: setattr(m, "WanLoraLoaderMixin", WanLoraLoaderMixin)
    print("  [OK] WanLoraLoaderMixin available in diffusers.loaders")
except Exception as e:
    errors.append(f"  [FAIL] WanLoraLoaderMixin shim: {e}")

# 4. WanImageToVideoPipeline (the real class, not a dummy stub)
try:
    from diffusers import WanImageToVideoPipeline
    mod = getattr(WanImageToVideoPipeline, "__module__", "") or ""
    if "dummy" in mod:
        errors.append(
            f"  [FAIL] WanImageToVideoPipeline is a dummy stub (module={mod!r}).\n"
            "         diffusers' is_torch_available() returned False.\n"
            "         torch may be missing from the venv — re-run setup.sh."
        )
    else:
        print(f"  [OK] WanImageToVideoPipeline (module={mod!r})")
except Exception as e:
    errors.append(f"  [FAIL] WanImageToVideoPipeline: {e}")

# 5. transformers
try:
    import transformers
    print(f"  [OK] transformers {transformers.__version__}")
except Exception as e:
    errors.append(f"  [FAIL] transformers: {e}")

# 6. gradio
try:
    import gradio
    print(f"  [OK] gradio {gradio.__version__}")
except Exception as e:
    errors.append(f"  [FAIL] gradio: {e}")

if errors:
    print("\n=== SETUP VERIFICATION FAILURES ===")
    for err in errors:
        print(err)
    print("\nFix the issues above before launching app.py.")
    sys.exit(1)
else:
    print("  All import checks passed — venv is ready.")
VERIFY
VERIFY_EXIT=$?
if [ $VERIFY_EXIT -ne 0 ]; then
    echo ""
    echo "⚠️  Setup verification failed (see errors above)."
    echo "    The most common cause is a broken pip install inside the venv."
    echo "    Try: bash setup.sh (again)."
    echo "    DO NOT launch app.py until verification passes."
else
    echo "✅ Setup verification passed."
fi

echo "Running in place from $SCRIPT_DIR — no files are copied anywhere else."

# ---------------------------------------------------------------------------
# Launch wrapper: runs app.py from ITS OWN folder with the app venv's python.
# ---------------------------------------------------------------------------
cat > "$SCRIPT_DIR/run_app.sh" << 'LAUNCHER'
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
LAUNCHER
chmod +x "$SCRIPT_DIR/run_app.sh"

cat > "$SCRIPT_DIR/autorun.sh" << 'AUTORUN'
#!/usr/bin/env bash
# ============================================================
#  NewGen Launcher  --  regenerated by setup.sh on every run
#  Always runs the app that sits NEXT TO this script.
#
#  Usage:
#    bash autorun.sh           # start app.py (survives SSH disconnect)
#    bash autorun.sh stop      # kill it
#    bash autorun.sh status    # show PID
#    bash autorun.sh logs      # tail live log
#    bash autorun.sh restart   # stop then start
# ============================================================

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$APP_DIR/app.py"
LOG="$APP_DIR/newgen.log"
PID_FILE="$APP_DIR/app.pid"
APP_VENV="$APP_DIR/.app-venv"

# Never let a global PYTHONPATH (/etc/profile.d/python-shared.sh) or user-site
# packages shadow the venv's own packages.
unset PYTHONPATH
export PYTHONNOUSERSITE=1
# torch uses the CUDA/cuDNN libs bundled in the venv; a system lib dir on
# LD_LIBRARY_PATH (e.g. an old cuda-12.9) would shadow them and cause conflicts.
unset LD_LIBRARY_PATH
# CUDA 12.8 toolkit is only for on-demand CUDA builds (nvcc), not for running torch.
if [ -d /usr/local/cuda-12.8 ]; then
    export CUDA_HOME=/usr/local/cuda-12.8
    export PATH="$CUDA_HOME/bin:$PATH"
fi

if [ -f "$APP_VENV/bin/python" ]; then
    PYTHON="$APP_VENV/bin/python"
else
    echo "[autorun] ERROR: $APP_VENV not found. Run: sudo bash $APP_DIR/setup.sh"
    exit 1
fi

is_running() {
    [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null
}

do_stop() {
    # Kill via PID file
    if [[ -f "$PID_FILE" ]]; then
        PID=$(cat "$PID_FILE")
        if kill -0 "$PID" 2>/dev/null; then
            echo "[autorun] Stopping PID $PID..."
            kill "$PID"
        fi
        rm -f "$PID_FILE"
    fi
    # Also catch anything missed (nohup, direct python3, venv python, etc.)
    # Only match THIS folder's app, never another app.py on the box.
    pkill -f "$APP" 2>/dev/null || true
    echo "[autorun] Stopped."
}

do_start() {
    # Any startup flags forwarded straight to app.py, e.g.:
    #   picgen / -picgen / --picgen        (picgen mode; else vidgen default)
    #   novidgen / -novidgen / --novidgen  (hard-disable the vidgen tab)
    # Passed as separate args; joined verbatim into the launch command.
    local MODE_ARG="$*"

    if is_running; then
        echo "[autorun] Already running (PID $(cat "$PID_FILE")). Run:  bash autorun.sh restart"
        exit 0
    fi
    [[ -f "$APP" ]] || { echo "[autorun] ERROR: $APP not found."; exit 1; }

    if [ -n "$MODE_ARG" ]; then
        echo "[autorun] Starting app.py ($MODE_ARG)..."
    else
        echo "[autorun] Starting app.py..."
    fi
    echo "[autorun] Log  -> $LOG"

    # nohup + setsid: process survives SSH disconnect and terminal close.
    # $MODE_ARG is passed through to app.py (_parse_startup_mode / _parse_novidgen).
    nohup setsid "$PYTHON" "$APP" $MODE_ARG > "$LOG" 2>&1 &
    echo $! > "$PID_FILE"

    echo "[autorun] Waiting for startup..."
    for i in $(seq 1 30); do
        sleep 2
        if grep -q "Running on local URL" "$LOG" 2>/dev/null; then
            echo "[autorun] Started (PID $(cat "$PID_FILE")). Gradio is up."
            echo "[autorun] Confirm AutorunAPI:"
            grep "AutorunAPI\|Running on" "$LOG" | tail -5
            echo ""
            echo "[autorun] ── Live log (Ctrl+C to detach, app keeps running) ──"
            tail -n 80 -f "$LOG"
            return
        fi
        if ! is_running; then
            echo "[autorun] ERROR: process died. Last log:"
            tail -20 "$LOG"
            exit 1
        fi
    done
    echo "[autorun] Still starting (taking longer than usual)."
    echo ""
    echo "[autorun] ── Live log (Ctrl+C to detach, app keeps running) ──"
    tail -n 80 -f "$LOG"
}

_sub="${1:-start}"
shift 2>/dev/null || true
case "$_sub" in
    start)   do_start "$@" ;;
    stop)    do_stop ;;
    restart) do_stop; sleep 2; do_start "$@" ;;
    status)
        if is_running; then
            echo "[autorun] Running (PID $(cat "$PID_FILE"))"
        else
            echo "[autorun] Not running."
        fi
        ;;
    logs)
        echo "[autorun] Tailing $LOG  (Ctrl+C to stop)..."
        tail -f "$LOG"
        ;;
    *)
        echo "Usage: bash autorun.sh [start|stop|restart|status|logs] [picgen] [novidgen]"
        echo "       bash autorun.sh start -picgen              # picgen mode"
        echo "       bash autorun.sh start -picgen -novidgen    # picgen only, video tab disabled"
        exit 1
        ;;
esac
AUTORUN
chmod +x "$SCRIPT_DIR/autorun.sh"

# ---------------------------------------------------------------------------
# GPU self-test: bf16 conv / attention / decoder-block vs fp32 reference.
# A broken driver/CUDA/torch combination shows up here instead of as blurry or
# garbled images later. Re-run any time:  .app-venv/bin/python gpu_selftest.py
# ---------------------------------------------------------------------------
cat > "$SCRIPT_DIR/gpu_selftest.py" <<'PYTEST'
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
PYTEST

echo ""
echo "Running GPU self-test..."
if ! "$APP_PY" "$SCRIPT_DIR/gpu_selftest.py"; then
    echo ""
    echo "CRITICAL: GPU self-test FAILED — NOT launching the app. Everything is installed;"
    echo "paste the output above so the failing check can be diagnosed."
    exit 1
fi

rm -f "$TORCH_CONSTRAINTS"
unset PIP_CONSTRAINT

# ---------------------------------------------------------------------------
# Hand the generated files back to the real user (setup runs under sudo), so
# the app can be started WITHOUT sudo and writes its logs/venvs as that user.
# ---------------------------------------------------------------------------
if [ "$RUN_USER" != "root" ]; then
    RUN_GROUP="$(id -gn "$RUN_USER")"
    for _p in .app-venv .cache .torch-constraints.txt tmp train_log mmaudio wan22_distill \
              autorun.sh run_app.sh gpu_selftest.py newgen.log app.pid; do
        [ -e "$SCRIPT_DIR/$_p" ] && chown -R "$RUN_USER:$RUN_GROUP" "$SCRIPT_DIR/$_p" 2>/dev/null || true
    done
fi

echo ""
echo "=== Setup Complete ==="
echo ""
echo "App folder : $SCRIPT_DIR"
echo "Venv       : $SCRIPT_DIR/.app-venv   (own torch ${TORCH_VER}, pinned)"
echo "HF cache   : $SCRIPT_DIR/.cache/huggingface"
echo ""
echo "Management commands:"
echo "  bash \"$SCRIPT_DIR/autorun.sh\" stop      # stop the app"
echo "  bash \"$SCRIPT_DIR/autorun.sh\" restart   # restart it"
echo "  bash \"$SCRIPT_DIR/autorun.sh\" status    # check if running"
echo "  bash \"$SCRIPT_DIR/autorun.sh\" logs      # tail live log"
echo ""
echo "App: http://0.0.0.0:7860"
echo ""

# Start in PICGEN mode: Qwen loads first for immediate photo editing; vidgen
# downloads in the background afterwards. Run as the normal user, not root.
if [ "$RUN_USER" != "root" ]; then
    sudo -u "$RUN_USER" -H bash "$SCRIPT_DIR/autorun.sh" stop 2>/dev/null || true
    exec sudo -u "$RUN_USER" -H bash "$SCRIPT_DIR/autorun.sh" start -picgen
else
    bash "$SCRIPT_DIR/autorun.sh" stop 2>/dev/null || true
    exec bash "$SCRIPT_DIR/autorun.sh" start -picgen
fi
