#!/bin/sh
# Offline tests for rustim notes:  sh tests/notes/run.sh [module]
# Every XDG folder and TMPDIR is private and thrown away afterwards, so a test
# can never read or change the real config, state or trust list.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
sandbox=$(mktemp -d "${TMPDIR:-/tmp}/rustim.XXXXXX")
trap 'rm -rf -- "$sandbox"' EXIT INT TERM
mkdir "$sandbox/config" "$sandbox/data" "$sandbox/state" "$sandbox/cache" "$sandbox/tmp"
cd "$root"

XDG_CONFIG_HOME=$sandbox/config \
XDG_DATA_HOME=$sandbox/data \
XDG_STATE_HOME=$sandbox/state \
XDG_CACHE_HOME=$sandbox/cache \
TMPDIR=$sandbox/tmp \
  nvim --headless --clean -u NONE -i NONE -l "$root/tests/notes/run.lua" "$@"
