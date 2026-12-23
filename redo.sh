#!/bin/bash
# redo.sh — stop the running app and restart it cleanly via autorun.sh.
# Always uses the isolated app venv python (never bare python3 / system python).
# Usage: bash /media/dev/Storage 2/system/generators/newgen/redo.sh
cd "/media/dev/Storage 2/system/generators/newgen"
exec bash "/media/dev/Storage 2/system/generators/newgen/autorun.sh" restart
