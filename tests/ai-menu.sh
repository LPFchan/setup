#!/usr/bin/env zsh
set -euo pipefail

ROOT=${0:A:h:h}
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export XDG_STATE_HOME="$TEST_TMP/state"
export STATE_DIR="$XDG_STATE_HOME/setup"
export SETUP_SOURCE_ONLY=1
mkdir -p "$HOME/.bashrc.d" "$HOME/.local/bin" "$STATE_DIR" "$TEST_TMP/bin"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

zsh_bin=$(command -v zsh 2>/dev/null) || {
    echo "ai-menu tests skipped (zsh unavailable)"
    exit 0
}

# shellcheck disable=SC1091
source "$ROOT/bin/setup"
# shellcheck disable=SC1091
source "$ROOT/files/ai-menu.sh"
cp "$ROOT/files/ai-menu" "$PAYLOAD_TARGET"
manage_block "$HOME/.zshrc" ai-menu "$BLOCK_CONTENT" upsert append >/dev/null

cat > "$TEST_TMP/bin/fzf" <<'EOF'
#!/bin/sh
printf 'launched\n' >> "$AI_MENU_TEST_LOG"
EOF
chmod +x "$TEST_TMP/bin/fzf"

run_zsh() {
    local shell_command="$zsh_bin -i -c ${(q)1}"
    case "$(uname -s)" in
        Darwin)
            AI_MENU_TEST_LOG="$TEST_TMP/launches" PATH="$TEST_TMP/bin:/usr/bin:/bin" \
                ZDOTDIR="$HOME" TERM=xterm-256color TMUX=test-session \
                script -q /dev/null "$zsh_bin" -i -c "$1" >/dev/null 2>&1
            ;;
        *)
            AI_MENU_TEST_LOG="$TEST_TMP/launches" PATH="$TEST_TMP/bin:/usr/bin:/bin" \
                ZDOTDIR="$HOME" TERM=xterm-256color TMUX=test-session \
                script -qec "$shell_command" /dev/null >/dev/null 2>&1
            ;;
    esac
}

run_ai() {
    AI_MENU_TEST_LOG="$TEST_TMP/launches" PATH="$TEST_TMP/bin:/usr/bin:/bin" \
        "$zsh_bin" -f -c 'source "$1"; shift; ai "$@"' zsh "$PAYLOAD_TARGET" "$@" >/dev/null 2>&1
}

# disable/enable toggle autolaunch without blocking explicit `ai` or mutating state hash.
block_hash_before=$(_state_hash)
run_ai disable
[[ -e "$STATE_DIR/ai-menu-autolaunch-disabled" ]] || fail "ai disable did not persist disabled state"
run_zsh 'exit'
[[ ! -e "$TEST_TMP/launches" ]] || fail "disabled ai-menu auto-launched during shell startup"
run_ai
[[ $(wc -l < "$TEST_TMP/launches") -eq 1 ]] || fail "ai disable blocked explicit ai invocation"
[[ $(_state_hash) == "$block_hash_before" ]] || fail "ai disable changed managed hash"

rm -f "$TEST_TMP/launches"
run_ai enable
[[ ! -e "$STATE_DIR/ai-menu-autolaunch-disabled" ]] || fail "ai enable did not clear disabled state"
run_zsh 'exit'
[[ $(wc -l < "$TEST_TMP/launches") -eq 1 ]] || fail "enabled ai-menu did not auto-launch during shell startup"
[[ $(_state_hash) == "$block_hash_before" ]] || fail "ai enable changed managed hash"

# Private Kimi installer bin directory is discoverable and launchable without being on PATH.
mkdir -p "$HOME/.kimi-code/bin"
cat > "$HOME/.kimi-code/bin/kimi" <<'EOF'
#!/bin/sh
printf 'kimi-dispatched:%s\n' "$#" >> "$AI_MENU_TEST_LOG"
EOF
cat > "$HOME/.local/bin/fzf-multicolumn" <<'EOF'
#!/bin/sh
case "$1" in --help) echo '--grid-span-prefix=STR'; exit ;; esac
cat > "$AI_MENU_GRID_INPUT"
printf 'tool\037kimi\037kimi\n'
EOF
chmod +x "$HOME/.kimi-code/bin/kimi" "$HOME/.local/bin/fzf-multicolumn"
rm -f "$TEST_TMP/launches"
AI_MENU_GRID_INPUT="$TEST_TMP/kimi-grid" run_ai
grep -q $'tool\037kimi\037kimi' "$TEST_TMP/kimi-grid" || fail "ai-menu omitted private Kimi absent from PATH"
grep -q '^kimi-dispatched:0$' "$TEST_TMP/launches" || fail "ai-menu did not dispatch private Kimi"

# A pre-capable fzf-multicolumn retries repair on every invocation (no permanent
# failure marker) and falls back to plain fzf if repair fails.
cat > "$HOME/.local/bin/fzf-multicolumn" <<'EOF'
#!/bin/sh
echo '--grid=COLS'
EOF
cat > "$TEST_TMP/bin/setup" <<'EOF'
#!/bin/sh
printf 'repair-attempt\n' >> "$AI_MENU_TEST_LOG"
EOF
cat > "$TEST_TMP/bin/fzf" <<'EOF'
#!/bin/sh
cat >/dev/null
printf 'neither\n'
EOF
chmod +x "$HOME/.local/bin/fzf-multicolumn" "$TEST_TMP/bin/setup" "$TEST_TMP/bin/fzf"
rm -f "$TEST_TMP/launches"
run_ai
run_ai
[[ $(grep -c repair-attempt "$TEST_TMP/launches") -eq 2 ]] \
    || fail "ai-menu did not retry repair for pre-capable fzf-multicolumn"
[[ ! -e "$STATE_DIR/ai-menu-grid-attempted" ]] || fail "legacy permanent failure marker was recreated"

# --- Recency store: stamp / HOME-skip / cap / history intake / epoch sort ---
STORE="$STATE_DIR/ai-menu-dirs"
DIRS="$TEST_TMP/dirs"
mkdir -p "$DIRS/alpha" "$DIRS/beta" "$DIRS/gamma"

stamp_dir() {
    PATH="$TEST_TMP/bin:/usr/bin:/bin" \
        "$zsh_bin" -f -c 'source "$1"; cd "$2" || exit; _ai_stamp_recent_dir' \
        zsh "$PAYLOAD_TARGET" "$1" >/dev/null 2>&1
}
run_intake() {
    PATH="$TEST_TMP/bin:/usr/bin:/bin" \
        "$zsh_bin" -f -c 'source "$1"; _ai_intake_history' \
        zsh "$PAYLOAD_TARGET" >/dev/null 2>&1
}
read_dirs() {
    PATH="$TEST_TMP/bin:/usr/bin:/bin" \
        "$zsh_bin" -f -c 'source "$1"; _ai_recent_dirs "$2"' \
        zsh "$PAYLOAD_TARGET" "${1:-10}" 2>/dev/null
}

rm -f "$STORE"
stamp_dir "$DIRS/alpha"
stamp_dir "$DIRS/beta"
stamp_dir "$DIRS/gamma"
store_before="$(cat "$STORE")"
stamp_dir "$HOME"
[[ "$(cat "$STORE")" == "$store_before" ]] || fail "stamping \$HOME modified the recency store"
[[ $(wc -l < "$STORE") -eq 3 && $(read_dirs 2 | wc -l) -eq 2 ]] \
    || fail "recency store did not preserve all entries while capping display"
[[ "$(read_dirs 2 | head -1)" == "$DIRS/gamma" ]] || fail "newest stamped dir was not first"
stamp_dir "$DIRS/alpha"
[[ "$(read_dirs 10 | head -1)" == "$DIRS/alpha" ]] || fail "re-stamped dir did not bubble to top"

# History intake: newest cd first, idempotent on rerun, stamped PWD outranks history.
rm -f "$STORE"
mkdir -p "$DIRS/h1" "$DIRS/h2"
printf 'cd %s\ncd %s\ncd /nonexistent-ai-menu-sentinel\n' "$DIRS/h1" "$DIRS/h2" > "$HOME/.zsh_history"
run_intake
[[ "$(read_dirs 10 | head -1)" == "$DIRS/h2" ]] || fail "intake did not surface newest history dir first"
store_snap="$(cat "$STORE")"
run_intake
[[ "$(cat "$STORE")" == "$store_snap" ]] || fail "re-running intake mutated the store"
stamp_dir "$DIRS/h1"
[[ "$(read_dirs 10 | head -1)" == "$DIRS/h1" ]] || fail "stamped dir did not outrank intaken history"
rm -f "$HOME/.zsh_history"

# Deterministic numeric epoch sort across fractional and legacy integer epochs.
rm -f "$STORE"
mkdir -p "$DIRS/s_lo" "$DIRS/s_hi" "$DIRS/leg_old" "$DIRS/leg_new"
{
    printf '1784653598.100000\t%s\n' "$DIRS/s_lo"
    printf '1784653598.900000\t%s\n' "$DIRS/s_hi"
    printf '1784653000\t%s\n'        "$DIRS/leg_old"
    printf '1784654000\t%s\n'        "$DIRS/leg_new"
} > "$STORE"
expected=$(printf '%s\n%s\n%s\n%s' "$DIRS/leg_new" "$DIRS/s_hi" "$DIRS/s_lo" "$DIRS/leg_old")
[[ "$(read_dirs 10)" == "$expected" ]] || fail "reader mis-ranked mixed integer/fraction epochs"

echo "ai-menu tests passed"
