#!/usr/bin/env bash
# ============================================================
#  NewGen VPS Launcher  --  run this on the VPS
#
#  Usage:
#    bash run.sh              # start in vidgen mode (default)
#    bash run.sh picgen       # start in picgen mode (Qwen loads first)
#    bash run.sh -picgen      # same as above
#    bash run.sh stop         # kill it
#    bash run.sh status       # show PID
#    bash run.sh logs         # tail live log
#    bash run.sh restart      # stop then start
#    bash run.sh restart picgen  # restart in picgen mode
#
#  Cloudflare Tunnel is set up automatically on first run.
#  Every start prints the HTTPS URL to both the terminal and newgen.log.
# ============================================================

APP_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$APP_DIR/app.py"
# Normal start: app output goes to a RAM-only live log (/dev/shm, removed on stop),
# shown in the terminal. NO newgen.log is written.
# With -debug / debug: output goes to $APP_DIR/newgen.log and the extra debug/trace
# output (logs/picgen_trace.log, [TRACE]/[WanVAE]/[WanOffload]/... lines) is enabled.
DEBUG_LOG="$APP_DIR/newgen.log"
LIVE_LOG="/dev/shm/newgen-live-$(id -u).log"
LOG="$LIVE_LOG"
PID_FILE="$APP_DIR/app.pid"
CLOUDFLARED_PID_FILE="$APP_DIR/cloudflared.pid"
CLOUDFLARE_URL_FILE="$APP_DIR/cloudflare-url.txt"
APP_VENV="$APP_DIR/.app-venv"
CLOUDFLARED_BIN="/usr/local/bin/cloudflared"
CLOUDFLARED_LOG="$APP_DIR/cloudflared.log"

# ---------------------------------------------------------------------------
# Python: prefer isolated venv, fall back to system python3
# ---------------------------------------------------------------------------
if [ -f "$APP_VENV/bin/python" ]; then
    PYTHON="$APP_VENV/bin/python"
else
    PYTHON="${PYTHON:-python3}"
fi

# ---------------------------------------------------------------------------
# Cloudflare Tunnel bootstrap
# Installs cloudflared once, starts it alongside the app on every run.
# ---------------------------------------------------------------------------
ensure_cloudflared() {
    # ── 1. Install binary if missing ──────────────────────────────────────
    if [ ! -f "$CLOUDFLARED_BIN" ]; then
        echo "[cloudflare] cloudflared not found — downloading..."
        ARCH="$(uname -m)"
        case "$ARCH" in
            x86_64)  CF_ARCH="amd64" ;;
            aarch64) CF_ARCH="arm64" ;;
            armv7l)  CF_ARCH="arm"   ;;
            *)       CF_ARCH="amd64" ;;
        esac
        CF_URL="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}"
        if command -v curl &>/dev/null; then
            curl -fsSL "$CF_URL" -o "$CLOUDFLARED_BIN"
        elif command -v wget &>/dev/null; then
            wget -q "$CF_URL" -O "$CLOUDFLARED_BIN"
        else
            echo "[cloudflare] ERROR: neither curl nor wget found — cannot download cloudflared."
            return 1
        fi
        chmod +x "$CLOUDFLARED_BIN"
        echo "[cloudflare] cloudflared installed at $CLOUDFLARED_BIN"
    else
        echo "[cloudflare] cloudflared already installed — skipping download."
    fi

    # ── 2. Kill any stale cloudflared process from a previous run ─────────
    if [ -f "$CLOUDFLARED_PID_FILE" ]; then
        OLD_PID=$(cat "$CLOUDFLARED_PID_FILE")
        if kill -0 "$OLD_PID" 2>/dev/null; then
            kill "$OLD_PID" 2>/dev/null
        fi
        rm -f "$CLOUDFLARED_PID_FILE"
    fi
    # Belt-and-suspenders: kill any orphaned cloudflared tunnels for this port
    pkill -f "cloudflared.*7860" 2>/dev/null || true
    sleep 1

    # ── 3. Start tunnel — quick URL mode (no Cloudflare account needed) ───
    rm -f "$CLOUDFLARE_URL_FILE" "$CLOUDFLARED_LOG"
    # VPS/container fixes:
    #  * 127.0.0.1, not "localhost": localhost can resolve to IPv6 ::1 while Gradio only
    #    listens on IPv4, which makes the tunnel return errors / hang.
    #  * --protocol http2 (TCP/443): the default QUIC (UDP/7844) is blocked on many GPU
    #    hosts (vast.ai, simplepod.io), so the URL prints but the tunnel never connects.
    #  * --edge-ip-version 4: avoids hosts without working IPv6.
    nohup setsid "$CLOUDFLARED_BIN" tunnel --no-autoupdate --protocol http2 --edge-ip-version 4 \
        --url http://127.0.0.1:7860 \
        > "$CLOUDFLARED_LOG" 2>&1 &
    echo $! > "$CLOUDFLARED_PID_FILE"
    echo "[cloudflare] Tunnel started (PID $!), waiting for URL..."

    # ── 4. Wait for the URL AND for a registered edge connection (up to 60 s) ──
    # The URL appears in the log before the tunnel can serve traffic; opening it too early
    # (or when registration never succeeds) shows a page that never loads.
    local CF_URL="" CF_CONNECTED=0
    for i in $(seq 1 60); do
        sleep 1
        CF_URL=$(grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' "$CLOUDFLARED_LOG" 2>/dev/null | head -1)
        if grep -q "Registered tunnel connection" "$CLOUDFLARED_LOG" 2>/dev/null; then
            CF_CONNECTED=1
        fi
        if [ -n "$CF_URL" ] && [ "$CF_CONNECTED" = "1" ]; then
            break
        fi
    done
    if [ -n "$CF_URL" ] && [ "$CF_CONNECTED" != "1" ]; then
        echo "[cloudflare] WARNING: URL issued but the tunnel has NOT connected to Cloudflare yet."
        echo "[cloudflare] Last cloudflared log lines (full log: $CLOUDFLARED_LOG):"
        tail -n 8 "$CLOUDFLARED_LOG" 2>/dev/null | sed 's/^/    /'
        echo "[cloudflare] If this persists, use the host's own port mapping for 7860 instead."
    fi

    if [ -n "$CF_URL" ]; then
        echo "$CF_URL" > "$CLOUDFLARE_URL_FILE"
        echo ""
        echo "╔══════════════════════════════════════════════════════╗"
        echo "║  SECURE ACCESS URL (HTTPS, encrypted, share-safe)   ║"
        echo "║                                                      ║"
        printf  "║  %-52s  ║\n" "$CF_URL"
        echo "║                                                      ║"
        echo "║  Open this in your browser. Changes each restart.   ║"
        echo "╚══════════════════════════════════════════════════════╝"
        echo ""
        # Also write it into the main app log so grep/logs subcommand shows it
        echo "[cloudflare] HTTPS URL: $CF_URL" >> "$LOG"
    else
        echo "[cloudflare] WARNING: tunnel started but URL not detected within 30s."
        echo "[cloudflare] Check $CLOUDFLARED_LOG for details."
    fi
}

stop_cloudflared() {
    if [ -f "$CLOUDFLARED_PID_FILE" ]; then
        PID=$(cat "$CLOUDFLARED_PID_FILE")
        if kill -0 "$PID" 2>/dev/null; then
            echo "[cloudflare] Stopping tunnel (PID $PID)..."
            kill "$PID"
        fi
        rm -f "$CLOUDFLARED_PID_FILE"
    fi
    pkill -f "cloudflared.*7860" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
is_running() {
    [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null
}

do_stop() {
    if [[ -f "$PID_FILE" ]]; then
        PID=$(cat "$PID_FILE")
        if kill -0 "$PID" 2>/dev/null; then
            echo "[run] Stopping PID $PID..."
            kill "$PID"
        fi
        rm -f "$PID_FILE"
    fi
    pkill -f "app\.py" 2>/dev/null || true
    # Old live-tail processes from earlier runs would print every line twice.
    pkill -f "tail -n 0 -f $LIVE_LOG" 2>/dev/null || true
    pkill -f "tail -n 0 -f $DEBUG_LOG" 2>/dev/null || true
    rm -f "$LIVE_LOG"
    stop_cloudflared
    echo "[run] Stopped."
}

# Args = any combination of mode/option flags, forwarded to app.py:
#   picgen / -picgen / --picgen   -> picgen mode (else vidgen default)
#   novidgen / -novidgen / --novidgen -> hard-disable the vidgen tab this session
#   nofp8 / -nofp8 / --nofp8      -> disable fp8 quantization (pure bf16, fastest on 64GB+ Blackwell)
do_start() {
    local MODE_ARG=""
    local mode_display="vidgen (default)"
    local want_picgen=0
    local want_novidgen=0
    local want_nofp8=0
    local want_updaterepo=0
    local want_debug=0
    local a flag
    for a in "$@"; do
        flag="${a#-}"; flag="${flag#-}"
        case "${flag,,}" in
            debug)       want_debug=1 ;;
            picgen)      want_picgen=1 ;;
            novidgen)    want_novidgen=1 ;;
            nofp8)       want_nofp8=1 ;;
            updaterepo)  want_updaterepo=1 ;;
        esac
    done
    if [[ "$want_picgen" == "1" ]]; then
        MODE_ARG="--picgen"
        mode_display="picgen"
    fi
    if [[ "$want_novidgen" == "1" ]]; then
        MODE_ARG="$MODE_ARG --novidgen"
        mode_display="$mode_display, no-vidgen (video tab disabled)"
    fi
    if [[ "$want_nofp8" == "1" ]]; then
        export NEWGEN_QWEN_FP8=0
        mode_display="$mode_display, pure bf16 (no fp8)"
    fi

    if is_running; then
        echo "[run] Already running (PID $(cat "$PID_FILE")). Run:  bash run.sh restart"
        # Show current tunnel URL if available
        if [ -f "$CLOUDFLARE_URL_FILE" ]; then
            echo "[run] Current HTTPS URL: $(cat "$CLOUDFLARE_URL_FILE")"
        fi
        exit 0
    fi
    [[ -f "$APP" ]] || { echo "[run] ERROR: $APP not found."; exit 1; }

    if [[ "$want_updaterepo" == "1" ]]; then
        if [[ -z "${HF_TOKEN:-}" ]]; then
            echo "[run] ERROR: -updaterepo requires HF_TOKEN to be set."
            echo "      Run:  export HF_TOKEN=hf_xxxxxxxxxxxxxxxxxxxx"
            echo "      Then: bash run.sh start -picgen -updaterepo"
            exit 1
        fi
        MODE_ARG="$MODE_ARG --updaterepo"
        mode_display="$mode_display, update-repo (merge+save+push to HF)"
        echo "[run] -updaterepo: will merge NSFW, save, and push to devindevine/picgen after model loads."
    fi

    if [[ "$want_debug" == "1" ]]; then
        LOG="$DEBUG_LOG"
        export NEWGEN_DEBUG=1 NEWGEN_TRACE=1
        mode_display="$mode_display, DEBUG"
        echo "[run] DEBUG mode: extra debug/trace output on; log file $LOG, trace file $APP_DIR/logs/picgen_trace.log"
    else
        LOG="$LIVE_LOG"
        export NEWGEN_DEBUG=0 NEWGEN_TRACE=0
        echo "[run] Normal mode: no log files written (add -debug for debug output + newgen.log)."
    fi

    echo "[run] Starting app.py in $mode_display mode..."
    [[ "$want_debug" == "1" ]] && echo "[run] Log  -> $LOG"

    # Auto-detect VRAM and enable pure bf16 on 64GB+ cards (faster on Blackwell)
    if [[ "$want_nofp8" == "0" ]] && command -v nvidia-smi &>/dev/null; then
        VRAM_MB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1)
        if [[ -n "$VRAM_MB" ]] && [[ "$VRAM_MB" -ge 61440 ]]; then  # 60GB threshold (64GB cards show ~63GB)
            export NEWGEN_QWEN_FP8=0
            echo "[run] Auto-detected ${VRAM_MB}MB VRAM (>=60GB) — enabling pure bf16 (fastest on big cards)."
            mode_display="$mode_display, pure bf16 (auto)"
        fi
    fi

    # Start Cloudflare Tunnel first so the URL is ready by the time the app loads
    ensure_cloudflared

    # nohup + setsid: process survives SSH disconnect and terminal close
    if [[ "$want_updaterepo" == "1" ]]; then
        export NEWGEN_SAVE_AND_PUSH=1
        # HF_TOKEN already exported in environment — passes through automatically
    fi
    nohup setsid "$PYTHON" "$APP" $MODE_ARG > "$LOG" 2>&1 &
    echo $! > "$PID_FILE"
    # Immediately unset so it doesn't bleed into subsequent commands or restarts
    unset NEWGEN_SAVE_AND_PUSH

    echo "[run] Started (PID $(cat "$PID_FILE")) — streaming live output:"
    echo "[run] ── Live log (Ctrl+C to detach, app keeps running) ──"
    tail -n 0 -f "$LOG" &
    _TAIL_PID=$!

    # Wait until Gradio is up or process dies, then print URL banner
    for i in $(seq 1 150); do
        sleep 2
        if grep -q "Running on local URL" "$LOG" 2>/dev/null; then
            echo ""
            echo "[run] ✓ Gradio is up."
            if [ -f "$CLOUDFLARE_URL_FILE" ]; then
                echo "  ► Open in browser: $(cat "$CLOUDFLARE_URL_FILE")"
            fi
            echo ""
            # Keep tailing — Ctrl+C detaches, app keeps running
            wait $_TAIL_PID 2>/dev/null
            return
        fi
        if ! is_running; then
            kill $_TAIL_PID 2>/dev/null
            echo ""
            echo "[run] ERROR: process died. Last log:"
            tail -20 "$LOG"
            exit 1
        fi
    done
    wait $_TAIL_PID 2>/dev/null
}

# ---------------------------------------------------------------------------
# Parse command
#
# Accepts flags in any order, e.g.:
#   bash run.sh -picgen
#   bash run.sh -picgen -novidgen
#   bash run.sh restart -picgen -novidgen
# The subcommand (start/stop/restart/status/logs/url) may be omitted (defaults
# to start). All mode/option flags (picgen/novidgen) are collected and passed
# through to do_start, which forwards them to app.py.
# ---------------------------------------------------------------------------
CMD="start"
MODE_FLAGS=()
for _arg in "$@"; do
    _f="${_arg#-}"; _f="${_f#-}"
    case "${_f,,}" in
        start|stop|restart|status|logs|url)
            CMD="${_f,,}"
            ;;
        picgen|novidgen|vidgen|nofp8|updaterepo|debug)
            MODE_FLAGS+=("$_arg")
            ;;
        *)
            # Unknown token — treat as a potential subcommand for the error path.
            CMD="${_f,,}"
            ;;
    esac
done

case "$CMD" in
    start)   do_start "${MODE_FLAGS[@]}" ;;
    stop)    do_stop ;;
    restart) do_stop; sleep 2; do_start "${MODE_FLAGS[@]}" ;;
    status)
        if is_running; then
            echo "[run] App running (PID $(cat "$PID_FILE"))"
        else
            echo "[run] App not running."
        fi
        if [ -f "$CLOUDFLARED_PID_FILE" ] && kill -0 "$(cat "$CLOUDFLARED_PID_FILE")" 2>/dev/null; then
            echo "[run] Cloudflare tunnel running (PID $(cat "$CLOUDFLARED_PID_FILE"))"
            [ -f "$CLOUDFLARE_URL_FILE" ] && echo "[run] HTTPS URL: $(cat "$CLOUDFLARE_URL_FILE")"
        else
            echo "[run] Cloudflare tunnel not running."
        fi
        ;;
    logs)
        if [[ -f "$LIVE_LOG" ]]; then LOG="$LIVE_LOG"; else LOG="$DEBUG_LOG"; fi
        echo "[run] Tailing $LOG  (Ctrl+C to stop)..."
        tail -f "$LOG"
        ;;
    url)
        if [ -f "$CLOUDFLARE_URL_FILE" ]; then
            echo "$(cat "$CLOUDFLARE_URL_FILE")"
        else
            echo "[run] No URL on file — is the app running?"
        fi
        ;;
    *)
        echo "Usage: bash run.sh [start|stop|restart|status|logs|url] [picgen] [novidgen] [nofp8] [updaterepo]"
        echo "       bash run.sh -picgen              # start in picgen mode"
        echo "       bash run.sh -picgen -nofp8       # picgen mode, pure bf16 (fastest on 64GB+ Blackwell)"
        echo "       bash run.sh -picgen -novidgen    # picgen only; video tab disabled, no vidgen downloads"
        echo "       bash run.sh restart -picgen      # restart in picgen mode (with vidgen)"
        echo "       bash run.sh -debug               # extra debug/trace output + newgen.log (works with any other flag and with restart)"
        echo "       bash run.sh url                  # print current HTTPS URL"
        echo "       bash run.sh -picgen -updaterepo  # merge NSFW, save+push to HF repo, then exit (needs HF_TOKEN)"
        exit 1
        ;;
esac
