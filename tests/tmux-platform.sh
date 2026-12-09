#!/usr/bin/env zsh
set -euo pipefail

ROOT=${0:A:h:h}
TEST_TMP=$(mktemp -d)
RM_BIN=$(command -v rm)
trap '$RM_BIN -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export XDG_STATE_HOME="$TEST_TMP/state"
export STATE_DIR="$XDG_STATE_HOME/setup"
export FAKE_BIN="$TEST_TMP/bin"
mkdir -p "$HOME/.local/bin" "$STATE_DIR" "$FAKE_BIN"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# shellcheck disable=SC1091
source "$ROOT/lib/script-helpers.sh"
# shellcheck disable=SC1091
source "$ROOT/files/tmux.sh"

# Exercise tmux's actual config parser and format evaluator when tmux is
# available: catches invalid syntax, broken nested padding aliases, and
# non-idempotent terminal-features on reload.
if tmux_bin=$(command -v tmux 2>/dev/null); then
    test_server="setup-hostname-format-$$"
    tmux_config="$TEST_TMP/tmux.conf"
    printf '%s\n' "$BLOCK_CONTENT" > "$tmux_config"
    SYSTEM_COLOR_HEX="#FF0000" SYSTEM_COLOR_TEXT_HEX="#FFFFFF" \
        "$tmux_bin" -L "$test_server" -f "$tmux_config" new-session -d
    "$tmux_bin" -L "$test_server" source-file "$tmux_config"
    "$tmux_bin" -L "$test_server" source-file "$tmux_config"
    rendered=$("$tmux_bin" -L "$test_server" display-message -p '#{p12:host_short}')
    rendered_host=$("$tmux_bin" -L "$test_server" display-message -p '#{host_short}')
    rendered_terminal_features=$("$tmux_bin" -L "$test_server" show-options -gs terminal-features)
    "$tmux_bin" -L "$test_server" kill-server
    [[ -n "$rendered_host" && "$rendered" == "$rendered_host"* && "${#rendered}" -ge 12 ]] \
        || fail "tmux hostname format rendered unexpectedly: '$rendered'"
    [[ $(printf '%s\n' "$rendered_terminal_features" | grep -cF 'xterm*:RGB') -eq 1 \
       && $(printf '%s\n' "$rendered_terminal_features" | grep -cF 'tmux*:RGB') -eq 1 \
       && $(printf '%s\n' "$rendered_terminal_features" | grep -cF 'tmux*:clipboard') -eq 1 ]] \
        || fail "tmux duplicated terminal features after repeated reloads: '$rendered_terminal_features'"
fi

cat > "$FAKE_BIN/uname" <<'EOF'
#!/bin/sh
echo Darwin
EOF
cat > "$FAKE_BIN/top" <<'EOF'
#!/bin/sh
echo 'CPU usage: 10.0% user, 15.0% sys, 75.0% idle'
EOF
cat > "$FAKE_BIN/memory_pressure" <<'EOF'
#!/bin/sh
echo 'System-wide memory free percentage: 60%'
EOF
cat > "$FAKE_BIN/brew" <<'EOF'
#!/bin/sh
[ "$1 $2" = 'install tmux' ] || exit 2
touch "$TEST_TMP/brew-invoked"
cat > "$FAKE_BIN/tmux" <<'INNER'
#!/bin/sh
exit 0
INNER
chmod +x "$FAKE_BIN/tmux"
EOF
chmod +x "$FAKE_BIN/uname" "$FAKE_BIN/top" "$FAKE_BIN/memory_pressure" "$FAKE_BIN/brew"

# Provide minimal POSIX utilities so the macOS simulation can run with
# PATH=$FAKE_BIN only — keeping /usr/bin out prevents the host's real tmux
# from shadowing the "tmux not found" path we need to exercise.
for utility in touch chmod cat dirname mkdir rm awk cp; do
    utility_path=$(command -v "$utility")
    ln -s "$utility_path" "$FAKE_BIN/$utility"
done

export TEST_TMP
export _SETUP_TMUX_BREW_CANDIDATES="$FAKE_BIN/brew"
PATH="$FAKE_BIN"
export PATH

_ensure_tmux
[[ -x "$FAKE_BIN/tmux" && -e "$TEST_TMP/brew-invoked" ]] \
    || fail "macOS dependency install did not invoke Homebrew to provide tmux"

_write_helper
helper_output=$($HELPER)
[[ "$helper_output" == "CPU 25% - RAM 40%" ]] \
    || fail "macOS helper output was '$helper_output'"

# Existing module-owned surfaces plus a missing executable must be repairable
# through `setup update`, which relies on an `outdated` live status.
rm -f "$FAKE_BIN/tmux"
has_managed_block() { return 0; }
if missing_output=$(status); then
    missing_rc=0
else
    missing_rc=$?
fi
[[ "$missing_rc" -eq 1 && "$missing_output" == *"outdated"* ]] \
    || fail "missing tmux should report outdated (rc=$missing_rc): '$missing_output'"

# If no supported macOS package manager exists, installation must fail before
# it writes any setup-owned configuration or helper.
NO_PKG_BIN="$TEST_TMP/no-package-manager"
mkdir -p "$NO_PKG_BIN"
cp "$FAKE_BIN/uname" "$FAKE_BIN/touch" "$NO_PKG_BIN/"
_SETUP_TMUX_BREW_CANDIDATES="$NO_PKG_BIN/missing-brew"
PATH="$NO_PKG_BIN"
export PATH
_write_helper() { touch "$TEST_TMP/helper-written"; }
_upsert_blocks() { touch "$TEST_TMP/blocks-written"; }
if install >"$TEST_TMP/install-output" 2>&1; then
    fail "install unexpectedly succeeded without tmux or a package manager"
fi
[[ ! -e "$TEST_TMP/helper-written" && ! -e "$TEST_TMP/blocks-written" ]] \
    || fail "install wrote module surfaces before satisfying the tmux dependency"

echo "tmux platform tests passed"
