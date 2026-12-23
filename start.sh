#!/bin/bash
# Start Newgen. Uses a systemd service when systemd is running (VMs / bare metal);
# otherwise (containers such as vast.ai / simplepod.io) falls back to autorun.sh.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$EUID" -ne 0 ]; then exec sudo bash "$0" "$@"; fi

APP_PY="$SCRIPT_DIR/.app-venv/bin/python"
if [ ! -x "$APP_PY" ]; then
    echo "ERROR: $SCRIPT_DIR/.app-venv not found. Run: bash $SCRIPT_DIR/setup.sh"
    exit 1
fi

if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 && [ "$(cat /proc/1/comm 2>/dev/null)" = "systemd" ]; then
    UNIT=/etc/systemd/system/newgen.service
    sed -e "s|/root/newgen|$SCRIPT_DIR|g" \
        -e "s|^ExecStart=.*|ExecStart=$APP_PY $SCRIPT_DIR/app.py -picgen -novidgen|" \
        -e "s|^Environment=\"HF_HOME=.*|Environment=\"HF_HOME=$SCRIPT_DIR/.cache/huggingface\"|" \
        "$SCRIPT_DIR/newgen.service" > "$UNIT"
    systemctl daemon-reload
    systemctl enable newgen.service
    systemctl restart newgen.service
    echo "✓ newgen service started!"
    echo "Check status: systemctl status newgen"
    echo "View logs: tail -f $SCRIPT_DIR/newgen.log"
else
    echo "systemd not available (container) — starting with autorun.sh"
    exec bash "$SCRIPT_DIR/autorun.sh" start -picgen -novidgen
fi
