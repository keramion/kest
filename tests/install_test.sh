#!/bin/sh
# Sandboxed shell tests for install.sh (--check, --wizard, --isolated,
# --as-default, --bin-dir, trailing slashes) and `rustim doctor`.
set -eu

REPO=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Fake minimal nvim executables (>= MIN_NVIM and too-old).
mkdir -p "$T/sysbin" "$T/oldbin"
cat > "$T/sysbin/nvim" <<'EOF'
#!/bin/sh
printf 'NVIM v0.13.0\nBuild type: Release\n'
EOF
cat > "$T/oldbin/nvim" <<'EOF'
#!/bin/sh
printf 'NVIM v0.11.0\nBuild type: Release\n'
EOF
chmod +x "$T/sysbin/nvim" "$T/oldbin/nvim"

assert_fail() {
  if "$@"; then
    printf 'FAIL: expected non-zero exit: %s\n' "$*" >&2
    exit 1
  fi
}

echo "1. Empty HOME --check fails with zero side effects"
assert_fail env HOME="$T/h1" XDG_CONFIG_HOME="$T/h1/.config" XDG_DATA_HOME="$T/h1/.local/share" \
  PATH="$T/sysbin:/usr/bin:/bin" EDITOR=nvim \
  "$REPO/install.sh" --check > "$T/out1"
[ ! -e "$T/h1" ] || { echo "FAIL: --check created files in HOME"; exit 1; }
grep -q 'export PATH="'"$T/h1/.local/bin"':\$PATH"' "$T/out1" || {
  echo "FAIL: broken PATH export hint:"; cat "$T/out1"; exit 1
}

echo "2. Isolated install + custom --bin-dir with trailing slash + doctor"
env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/sysbin:/usr/bin:/bin" \
  "$REPO/install.sh" --isolated --bin-dir "$T/custom/bin/" >/dev/null
# Verify trailing slashes on both --bin-dir and PATH entries normalize cleanly.
out2=$(env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin/:$T/sysbin:/usr/bin:/bin" EDITOR=rustim \
  "$T/custom/bin/rustim" doctor)
printf '%s\n' "$out2" | grep -q "ok: $T/custom/bin is in PATH"
assert_fail env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin:$T/sysbin:/usr/bin:/bin" EDITOR=nvim \
  "$T/custom/bin/rustim" doctor --as-default >/dev/null

echo "3. Vendored nvim + no system nvim: doctor must NOT claim system nvim exists"
mkdir -p "$T/tools" "$T/h2/.local/share/rustim/vendor/bin"
for t in awk basename cat chmod cp dirname grep ln mkdir mktemp mv printf readlink rm sed test tr uname; do
  tp=$(command -v "$t" 2>/dev/null || true)
  [ -n "$tp" ] && [ ! -e "$T/tools/$t" ] && ln -s "$tp" "$T/tools/$t"
done
cp "$T/sysbin/nvim" "$T/h2/.local/share/rustim/vendor/bin/nvim"
: > "$T/h2/.local/share/rustim/vendor/.rustim-vendor"
out3=$(env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin:$T/tools" EDITOR=rustim \
  "$T/custom/bin/rustim" doctor)
printf '%s\n' "$out3" | grep -q "ok: vendored nvim 0.13.0"
if printf '%s\n' "$out3" | grep -q "system nvim"; then
  echo "FAIL: vendored nvim leaked as system nvim:"; printf '%s\n' "$out3"; exit 1
fi

echo "4. Launcher is a directory -> fail cleanly"
mkdir -p "$T/hdir/.config" "$T/hdir/.local/bin/rustim"
assert_fail env HOME="$T/hdir" XDG_CONFIG_HOME="$T/hdir/.config" XDG_DATA_HOME="$T/hdir/.local/share" \
  PATH="$T/hdir/.local/bin:$T/sysbin:/usr/bin:/bin" \
  "$REPO/install.sh" --check > "$T/out4"
grep -q "is a directory" "$T/out4"

echo "5. --wizard without TTY fails, --as-default check passes after --as-default install"
assert_fail env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin:$T/sysbin:/usr/bin:/bin" \
  "$REPO/install.sh" --wizard </dev/null >/dev/null 2>&1
env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin:$T/sysbin:/usr/bin:/bin" \
  "$REPO/install.sh" --as-default --bin-dir "$T/custom/bin" >/dev/null
env HOME="$T/h2" XDG_CONFIG_HOME="$T/h2/.config" XDG_DATA_HOME="$T/h2/.local/share" \
  PATH="$T/custom/bin:$T/sysbin:/usr/bin:/bin" EDITOR=nvim \
  "$T/custom/bin/rustim" doctor --as-default >/dev/null

echo "ALL_INSTALL_TESTS_PASSED"
