#!/usr/bin/env bash
# Check the Linux window (title bar, buttons, move, resize, second launch)
# against a real window manager that nobody sees.
#
#   scripts/dev/window-harness.sh <bundle-folder> [options] [scenario ...]
#
#   --session wayland|x11|both   compositor to run in (default: both)
#   --scale N                    output scale, Wayland only (default: 1); needs
#                                kscreen-doctor
#   --out DIR                    where pictures and results go
#                                (default: a new folder under $TMPDIR)
#   scenario                     1 2 3 4 5 6 7 8 9 11 or "timing" (default: 1-9)
#
# <bundle-folder> is a release bundle (flutter build linux --release). A debug
# bundle works except for scenario 8: debug builds may run more than once.
#
# Everything runs in a virtual X server (Xvfb) with its own KWin, its own D-Bus
# session and empty home, config, data and runtime folders. The caller's
# display, session bus and folders are never passed on. Needs: Xvfb,
# kwin_wayland and/or kwin_x11, dbus-run-session, ImageMagick (import),
# libXtst, python3 with dbus and gi.
set -euo pipefail

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit "${1:-0}"; }
[[ $# -ge 1 ]] || usage 2
[[ "$1" != "-h" && "$1" != "--help" ]] || usage 0

here="$(cd "$(dirname "$0")" && pwd)"
bundle="$(cd "$1" && pwd)"; shift
[[ -x "$bundle/handu_forge" ]] || { echo "no handu_forge in $bundle" >&2; exit 2; }
for tool in Xvfb dbus-run-session import python3 setsid prlimit; do
  command -v "$tool" >/dev/null || { echo "missing: $tool" >&2; exit 2; }
done

out=""
sessions=(wayland x11)
args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="$2"; shift 2 ;;
    --session)
      case "$2" in
        both) ;;
        wayland | x11) sessions=("$2") ;;
        *) echo "unknown session: $2" >&2; exit 2 ;;
      esac
      shift 2 ;;
    *) args+=("$1"); shift ;;
  esac
done
[[ -n "$out" ]] || out="$(mktemp -d "${TMPDIR:-/tmp}/window-harness.XXXXXX")"
mkdir -p "$out"; out="$(cd "$out" && pwd)"

root=""
pid=""
cleanup() {
  # Only the process group started below, never a program found by name.
  if [[ -n "$pid" ]]; then
    kill -TERM -- "-$pid" 2>/dev/null || true
    sleep 0.3
    kill -KILL -- "-$pid" 2>/dev/null || true
  fi
  [[ -z "$root" ]] || rm -rf "$root"
  root="" pid=""
}
trap cleanup EXIT
trap 'exit 130' INT TERM

rc=0
for session in "${sessions[@]}"; do
  # A short path: a socket's path may not be longer than 107 characters.
  root="$(mktemp -d /tmp/hfwin.XXXXXX)"
  mkdir -p "$root"/{home,config,data,state,cache,tmp}
  mkdir -m 700 "$root/run"
  # An empty environment: no DISPLAY, WAYLAND_DISPLAY or session bus of the
  # caller. A core limit of one byte makes the kernel skip the core dump, and
  # KDE_DEBUG turns KDE's crash handler off: either would report a crash in
  # here on the caller's desktop.
  setsid env -i \
    PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 USER="${USER:-harness}" TMPDIR="$root/tmp" \
    HOME="$root/home" XDG_CONFIG_HOME="$root/config" XDG_DATA_HOME="$root/data" XDG_STATE_HOME="$root/state" \
    XDG_CACHE_HOME="$root/cache" XDG_RUNTIME_DIR="$root/run" \
    LIBGL_ALWAYS_SOFTWARE=1 NO_AT_BRIDGE=1 GTK_A11Y=none QT_FORCE_STDERR_LOGGING=1 KDE_DEBUG=1 \
    HF_CALLER_DISPLAY="${DISPLAY:-}" HF_HARNESS_ROOT="$root" \
    prlimit --core=1:1 dbus-run-session -- \
    python3 "$here/window_harness.py" --bundle "$bundle" --out "$out" --session "$session" "${args[@]}" 2>>"$out/$session.log" &
  pid=$!
  wait "$pid" || { rc=1; tail -n 5 "$out/$session.log" >&2; }
  cleanup
done
echo "pictures and logs: $out"
exit "$rc"
