#!/bin/zsh
set -eu
HERE=${0:A:h}
MODE=${1:?Modus fehlt: offline-local, online-original oder online-local}
if [[ -x /opt/homebrew/bin/python3 ]]; then
  PYTHON=/opt/homebrew/bin/python3
else
  PYTHON=/usr/bin/python3
fi
case "$MODE" in
  online-original)
    exec "$PYTHON" "$HERE/sims4_modes.py" restore
    ;;
  offline-local|online-local)
    "$PYTHON" "$HERE/sims4_modes.py" prepare --mode "$MODE"
    exec "$PYTHON" "$HERE/sims4_modes.py" apply --mode "$MODE"
    ;;
  *)
    print -u2 'Unbekannter Modus.'
    exit 2
    ;;
esac
