#!/usr/bin/env bash
# Prints the riskiest update in a Dependabot PR event: patch | minor | major | unknown.
# Only Dependabot's own summary lines are read; release notes quoted in the body are ignored.
set -euo pipefail
. "$(dirname "$0")/semver.sh"
pairs=$({ jq -r .pull_request.title "$1"; jq -r '.pull_request.body // ""' "$1" | grep -E '^(Bumps|Updates) ' || true; } | version_pairs || true)
[[ -n $pairs ]] || { echo unknown; exit 0; }
worst=0
while read -r from to; do
  case $(semver_type "$from" "$to") in
    patch) r=1 ;; minor) r=2 ;; major) r=3 ;; *) r=4 ;;
  esac
  ((r > worst)) && worst=$r
done <<<"$pairs"
case $worst in 1) echo patch ;; 2) echo minor ;; 3) echo major ;; *) echo unknown ;; esac
