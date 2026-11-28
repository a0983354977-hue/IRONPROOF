#!/usr/bin/env bash
# PROMETHEUS - install a Linux desktop entry (application menu + desktop icon).
#
# Run once:
#   bash scripts/install_desktop_shortcut.sh
#
# On WSL this creates the .desktop file inside the Linux home; Windows desktop
# integration is handled by scripts/make_shortcuts.ps1 on the Windows side.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APPS="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
DESKTOP_DIR="$HOME/Desktop"
ENTRY="$APPS/prometheus-ui.desktop"

mkdir -p "$APPS"
cat > "$ENTRY" <<EOF
[Desktop Entry]
Type=Application
Name=PROMETHEUS Console
Comment=Offline read-only observation console (observation/1)
Exec=bash "$ROOT/start_prometheus_ui.sh"
Path=$ROOT
Terminal=true
Icon=utilities-terminal
Categories=Development;
EOF
chmod +x "$ENTRY"
echo "[OK] $ENTRY"

if [ -d "$DESKTOP_DIR" ]; then
  cp "$ENTRY" "$DESKTOP_DIR/prometheus-ui.desktop"
  chmod +x "$DESKTOP_DIR/prometheus-ui.desktop"
  # GNOME requires the trusted flag before a desktop icon will launch.
  command -v gio >/dev/null 2>&1 && \
    gio set "$DESKTOP_DIR/prometheus-ui.desktop" metadata::trusted true 2>/dev/null || true
  echo "[OK] $DESKTOP_DIR/prometheus-ui.desktop"
else
  echo "[INFO] no ~/Desktop; use the application menu entry instead."
fi
