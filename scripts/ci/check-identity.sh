#!/usr/bin/env bash
# The project has one name, handuFORGE, and names no company. Its former names
# may stand only where old data, old installs or history need them.
#   scripts/ci/check-identity.sh
# Fails when a tracked file, or its path, holds a former name that the list
# below does not allow there. A new entry needs a reason: something that finds
# or describes an old install, or a record of what was true then.
set -euo pipefail
cd "$(dirname "$0")/../.."

company='handu.?corporation'
product='handu.?data.?studio' # also handu-data-studio and handudatastudio
app_id='com\.handu\.datastudio'
any="$company|$product|$app_id"

declare -A allowed
allow() { # names, paths...
  local names="$1" path
  shift
  for path in "$@"; do allowed["$path"]="$names"; done
}

# Old data folders.
allow "$any" crates/core/src/paths.rs
# Passwords saved under the old application id.
allow "$app_id" crates/core/src/identity.rs crates/credentials/src/lib.rs
# Old project files, background-runtime units and release files.
allow "$product" crates/project/src/manifest.rs crates/governance/src/catalog/annotations.rs crates/governance/tests/catalog.rs \
  crates/service/src/systemd.rs crates/updater/src/artifact.rs
# Upgrades of old packages.
allow "$product" scripts/package/linux.sh scripts/package/windows.iss
# Documents that say where old data is.
allow "$any" INSTALLATION.md docs/architecture/overview.md
allow "$product|$app_id" KNOWN_ISSUES.md docs/architecture/project-format.md docs/architecture/security.md
# Records of what was true at the time; they are not rewritten.
allow "$any" CHANGELOG.md ISSUE_REGISTER.md MASTER_PROMPT.md TEST_REPORT.md docs/plans/windows-macos-0.2.1.md
while IFS= read -r path; do allow "$any" "$path"; done < <(git ls-files 'docs/adr/*.md')
# This list.
allow "$any" scripts/ci/check-identity.sh

failed=0
report() { # file, line, name
  echo "::error file=$1,line=$2::former name \"$3\" (allowed places: scripts/ci/check-identity.sh)"
  failed=1
}
shopt -s nocasematch
# git grep ends with 1 when nothing matches and with more on a real error.
hits="$(git grep -InioE -e "$any" -- . || [[ $? == 1 ]])"
while IFS=: read -r file line name; do
  [[ -n "$file" ]] || continue
  names="${allowed["$file"]:-}"
  [[ -n "$names" && "$name" =~ ^($names)$ ]] || report "$file" "$line" "$name"
done <<< "$hits"
paths="$(git ls-files)"
while IFS= read -r file; do
  if [[ "$file" =~ $any ]]; then report "$file" 1 "${BASH_REMATCH[0]}"; fi
done <<< "$paths"
if [[ "$failed" == 0 ]]; then echo "identity: no former name outside the allowed places"; fi
exit "$failed"
