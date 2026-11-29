#!/usr/bin/env bash
# HDMI-RX audio watcher: episode decisions, sysfs/pw-dump parsing, helper call.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if out="$(python3 -I "${HERE}/hdmirx-audio-watch.test.py" 2>&1)"; then
  printf 'hdmirx-audio-watch: %s\n' "$(printf '%s\n' "${out}" | grep -E '^Ran [0-9]+ tests')" 
  exit 0
fi
printf '%s\n' "${out}"
exit 1
