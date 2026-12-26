#!/usr/bin/env bash
# The package's postinst ends a runtime that still runs the program an upgrade
# replaced, and no other one.
#   scripts/ci/test-deb-upgrade.sh
# Installs small packages into a temporary folder; needs dpkg, not root.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
pids=()
trap 'kill "${pids[@]}" 2>/dev/null || true; rm -rf "$work"' EXIT
root="$work/root"
mkdir -p "$root/var/lib/dpkg/updates" "$root/var/lib/dpkg/info" "$root/elsewhere"
touch "$root/var/lib/dpkg/status"

package() { # version
  local d="$work/pkg-$1"
  mkdir -p "$d/DEBIAN" "$d/opt/handu-forge/lib"
  cp "$(readlink -f "$(command -v sleep)")" "$d/opt/handu-forge/lib/hds-runtime"
  printf 'Package: hds-upgrade-test\nVersion: %s\nArchitecture: all\nMaintainer: t\nDescription: t\n' "$1" > "$d/DEBIAN/control"
  install -m 0755 "$here/scripts/package/assets/postinst" "$d/DEBIAN/postinst"
  dpkg-deb --build --root-owner-group "$d" "$work/$1.deb" >/dev/null
}
put() { # version
  dpkg --root="$root" --log="$work/log" --force-not-root --force-script-chrootless --force-bad-path -i "$work/$1.deb" >/dev/null
}
runs() { kill -0 "$1" 2>/dev/null && [ "$(ps -o stat= -p "$1" | cut -c1)" != Z ]; }

package 1.0
package 2.0
put 1.0
program="$root/opt/handu-forge/lib/hds-runtime"
"$program" 300 & old=$!
# A program of the same name that is not the package's.
cp "$program" "$root/elsewhere/hds-runtime"
"$root/elsewhere/hds-runtime" 300 & other=$!
pids=("$old" "$other")
sleep 0.5
rm "$root/elsewhere/hds-runtime"
put 2.0
sleep 0.5
if runs "$old"; then
  echo "the replaced program still runs: $(readlink "/proc/$old/exe")" >&2
  exit 1
fi
runs "$other" || { echo "a program of someone else was ended" >&2; exit 1; }
echo "Upgrade of a running background runtime: passed"
