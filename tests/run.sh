#!/usr/bin/env bash
# Run every headless spec. Usage: tests/run.sh [spec-name ...]
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

if [ $# -gt 0 ]; then
  specs=()
  for name in "$@"; do
    specs+=("tests/${name%_spec.lua}_spec.lua")
  done
else
  specs=(tests/*_spec.lua)
fi

status=0
for spec in "${specs[@]}"; do
  echo "== $spec"
  if ! nvim --headless -u NONE -l "$spec"; then
    status=1
  fi
  echo
done

if [ $status -eq 0 ]; then
  echo "all specs passed"
else
  echo "FAILURES"
fi
exit $status
