#!/system/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 ionx-core contributors
# Inspired by ghostlock-play3's hot-upgrade flow (never touches the root provider).
#
# Hot-upgrade a running ionx-core daemon WITHOUT rerunning the exploit or
# touching the exploit's root/payload holder.
#
# Run as ROOT on device (e.g. from an existing root shell, or via an ionx client:
#   ionx -c "sh /path/to/upgrade_su_daemon.sh --new /path/to/new_bin --socket /path/to/sock"
#
# Options:
#   --new PATH     required: new ionx-core binary to install
#   --socket PATH  socket of the daemon to restart (default: IONX_SOCK or running default)
#   --target PATH  binary path to replace (default: readlink /proc/<daemon_pid>/exe)
set -u

NEW=""
SOCK="${IONX_SOCK:-}"
TARGET=""

while [ $# -gt 0 ]; do
  case "$1" in
    --new) NEW="$2"; shift 2 ;;
    --socket) SOCK="$2"; shift 2 ;;
    --target) TARGET="$2"; shift 2 ;;
    -h|--help) echo "usage: upgrade_su_daemon.sh --new BIN [--socket SOCK] [--target OLD_BIN]"; exit 0 ;;
    *) shift ;;
  esac
done

if [ "$(id -u)" != "0" ]; then
  echo "UPGRADE_FAIL must run as root" >&2
  exit 1
fi
if [ -z "$NEW" ] || [ ! -f "$NEW" ]; then
  echo "UPGRADE_FAIL missing --new binary" >&2
  exit 1
fi
if [ -z "$SOCK" ]; then
  SOCK="/data/local/tmp/ionx-core.sock"
fi
PIDF="${SOCK%/*}/ionx.pid"

OPID=""
[ -f "$PIDF" ] && OPID=$(cat "$PIDF" 2>/dev/null)

if [ -z "$TARGET" ] && [ -n "$OPID" ] && [ -e "/proc/$OPID/exe" ]; then
  TARGET=$(readlink "/proc/$OPID/exe" 2>/dev/null || true)
  TARGET=${TARGET%" (deleted)"}
fi

# Fallback: if no pidfile (legacy daemon) or stale pidfile, locate a root daemon
# process whose executable matches $TARGET (or if TARGET unset, listen on socket).
if [ -z "$TARGET" ] || { [ -n "$OPID" ] && [ ! -d "/proc/$OPID" ]; }; then
  for d in /proc/[0-9]*; do
    p=${d#/proc/}
    [ "$p" != "$$" ] || continue
    u=$(awk '/^Uid:/ {print $2}' "$p/status" 2>/dev/null || true)
    [ "$u" = "0" ] || continue
    ex=$(readlink "$p/exe" 2>/dev/null || true)
    ex=${ex%" (deleted)"}
    if [ -z "$TARGET" ]; then
      [ -n "$ex" ] || continue
      case "$ex" in *ionx*) TARGET="$ex" ;; *) continue ;; esac
    fi
    if [ "$ex" = "$TARGET" ]; then
      OPID="$p"
      break
    fi
  done
fi
if [ -z "$TARGET" ]; then
  echo "UPGRADE_FAIL cannot determine target binary; pass --target PATH" >&2
  exit 1
fi

# Atomically replace binary (old running inode stays valid until restart).
TMP="$TARGET.new.$$"
cp "$NEW" "$TMP" || { echo "UPGRADE_FAIL cp" >&2; exit 1; }
chmod 755 "$TMP" || { echo "UPGRADE_FAIL chmod" >&2; exit 1; }
mv -f "$TMP" "$TARGET" || { echo "UPGRADE_FAIL mv" >&2; exit 1; }

# Ask old daemon to stop gracefully via socket 'Q' (fallback to SIGTERM on pidfile pid).
"$TARGET" --socket "$SOCK" --stop >/dev/null 2>&1 || true
if [ -n "$OPID" ]; then
  kill -0 "$OPID" 2>/dev/null && kill "$OPID" 2>/dev/null || true
fi
i=0
while [ $i -lt 30 ]; do
  [ -S "$SOCK" ] || break
  i=$((i + 1))
  sleep 0.1
done

# Start the new daemon with the same socket path.
"$TARGET" --socket "$SOCK" --daemonize || { echo "UPGRADE_FAIL start" >&2; exit 1; }

i=0
while [ $i -lt 40 ]; do
  if [ -S "$SOCK" ] && "$TARGET" --socket "$SOCK" --ping >/dev/null 2>&1; then
    echo "SU_UPGRADE_OK socket=$SOCK target=$TARGET"
    exit 0
  fi
  i=$((i + 1))
  sleep 0.1
done
echo "UPGRADE_FAIL new daemon not answering on $SOCK" >&2
exit 1
