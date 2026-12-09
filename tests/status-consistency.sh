#!/usr/bin/env zsh
set -euo pipefail

ROOT=${0:A:h:h}
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export XDG_STATE_HOME="$TEST_TMP/state"
export LINUX_SETUP_SOURCE_URL="file://$ROOT"
export SETUP_SOURCE_ONLY=1
mkdir -p "$HOME" "$XDG_STATE_HOME"

# shellcheck disable=SC1091
source "$ROOT/bin/setup"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" message="$3"
    [[ "$actual" == "$expected" ]] || fail "$message (expected '$expected', got '$actual')"
}

fixtures="$TEST_TMP/fixtures"
mkdir -p "$fixtures"

cat > "$fixtures/live-outdated.sh" <<'EOF'
# setup-module: live-block
status() {
    local count_file="$TEST_TMP/probe-count"
    printf '%s\n' "$(( $(cat "$count_file" 2>/dev/null || echo 0) + 1 ))" > "$count_file"
    printf '%-25s %-12s local=%s remote=%s target=%s\n' \
        "live-block" "outdated" "aaaaaaa" "bbbbbbb" "$HOME/.zshrc"
    return 1
}
EOF

cat > "$fixtures/uninstalled.sh" <<'EOF'
# setup-module: absent
status() {
    printf '%-25s %-12s\n' "absent" "uninstalled"
    return 2
}
update() { touch "$TEST_TMP/uninstalled-update-invoked"; }
EOF

cat > "$fixtures/current-update.sh" <<'EOF'
# setup-module: current-update
status() {
    printf '%-25s %-12s local=%s remote=%s target=%s\n' \
        "current-update" "current" "same" "same" "$HOME/.local/current-update"
    return 0
}
update() { touch "$TEST_TMP/current-update-invoked"; }
EOF

cat > "$fixtures/outdated-update.sh" <<'EOF'
# setup-module: outdated-update
status() {
    printf '%-25s %-12s local=%s remote=%s target=%s\n' \
        "outdated-update" "outdated" "old" "new" "$HOME/.local/outdated-update"
    return 1
}
update() { touch "$TEST_TMP/outdated-update-invoked"; }
EOF

cat > "$fixtures/probe-error.sh" <<'EOF'
# setup-module: probe-error
status() { echo "probe-error failed"; return 3; }
update() { touch "$TEST_TMP/probe-error-update-invoked"; }
EOF

fetch_payload() { cp "$fixtures/$1" "$2"; }

export TEST_TMP
record_script_state live-block hash aaaaaaa aaaaaaa

fields=$(script_status_fields live-block '~/.zshrc' live-outdated.sh)
IFS=$'\t' read -r target state display local_ref remote_ref installed extra <<< "$fields"
assert_eq outdated "$state" "live probe must override equal cached refs"
assert_eq 1 "$installed" "outdated live module is installed"
assert_eq 1 "$(cat "$TEST_TMP/probe-count")" "one adapter evaluation must invoke status once"

cli=$(status_one live-block '~/.zshrc' script live-outdated.sh)
[[ "$cli" == *"outdated"* && "$cli" == *"local=aaaaaaa remote=bbbbbbb"* ]] \
    || fail "CLI normalization must reflect the same live result: $cli"
assert_eq 2 "$(cat "$TEST_TMP/probe-count")" "one CLI row evaluation must invoke status once"

# Perf guard: checkbox callbacks must use zsh-native operations instead of
# spawning grep/wc/cp/mv per row.
(
    grep() { fail "picker callback spawned grep"; }
    wc() { fail "picker callback spawned wc"; }
    cp() { fail "picker callback spawned cp"; }
    mv() { fail "picker callback spawned mv"; }
    local picker_fast="$TEST_TMP/picker-fast" delim=$'\x1f'
    mkdir -p "$picker_fast"
    SETUP_PICKER_SNAPSHOT_FILE="$picker_fast/snapshot.tsv"
    SETUP_PICKER_SELECTION_FILE="$picker_fast/selected"
    SETUP_PICKER_POSITION_FILE="$picker_fast/position"
    SETUP_PICKER_RENDER_FILE="$picker_fast/rendered"
    SETUP_PICKER_DETAIL_HEADER_FILE="$picker_fast/detail-header"
    SETUP_PICKER_CALLBACK_SCRIPT="$picker_fast/callbacks.zsh"
    SETUP_PICKER_DELIM="$delim"
    SETUP_PICKER_ENV_SUMMARY=fast
    printf '%s\n' \
        $'alpha\ttarget\tfile\tsource\tcurrent\t1\t0\t0\talpha detail' \
        $'beta\ttarget\tfile\tsource\tuninstalled\t0\t0\t0\tbeta detail' \
        > "$SETUP_PICKER_SNAPSHOT_FILE"
    : > "$SETUP_PICKER_SELECTION_FILE"
    : > "$SETUP_PICKER_POSITION_FILE"
    : > "$SETUP_PICKER_RENDER_FILE"
    : > "$SETUP_PICKER_DETAIL_HEADER_FILE"
    _setup_picker_transform checkbox alpha >/dev/null
    _setup_picker_render >/dev/null
    _setup_picker_header >/dev/null
)

fetch_manifest() { cp "$TEST_TMP/manifest.tsv" "$MANIFEST_FILE"; }
fetch_checksums() { :; }
cat > "$TEST_TMP/manifest.tsv" <<'EOF'
# module	target	mode	source
current-update	~/.local/current-update	script	current-update.sh
outdated-update	~/.local/outdated-update	script	outdated-update.sh
absent	~/.local/absent	script	uninstalled.sh
probe-error	~/.local/probe-error	script	probe-error.sh
EOF
if cmd_update_output=$(cmd_update 2>&1); then cmd_update_rc=0; else cmd_update_rc=$?; fi
[[ "$cmd_update_rc" -ne 0 ]] || fail "setup update masked a failed script probe"
[[ ! -e "$TEST_TMP/current-update-invoked" ]] || fail "setup update updated a current module"
[[ -e "$TEST_TMP/outdated-update-invoked" ]] || fail "setup update skipped an outdated module"
[[ ! -e "$TEST_TMP/uninstalled-update-invoked" ]] || fail "setup update updated an uninstalled module"
[[ "$cmd_update_output" == *"1 new module(s) available: absent"* ]] || fail "uninstalled module not reported as new"
[[ ! -e "$TEST_TMP/probe-error-update-invoked" ]] || fail "setup update ran after failed status probe"

# A selected/current setup reinstall is deferred until last and must still see
# FORCE=1, then restore FORCE afterward.
managed_picker() { printf '%s\n' fzf-multicolumn; }
cat > "$TEST_TMP/manifest.tsv" <<'EOF'
# module	target	mode	source
setup	~/.local/bin/setup	0755	bin/setup
EOF
mkdir -p "$HOME/.local/bin"
printf '# setup-module: setup\n' > "$HOME/.local/bin/setup"
printf '0\n' > "$TEST_TMP/fzf-count"
fzf-multicolumn() {
    local n delim=$'\x1f'
    cat >/dev/null; n=$(( $(cat "$TEST_TMP/fzf-count") + 1 )); printf '%s\n' "$n" > "$TEST_TMP/fzf-count"
    case "$n" in
        1)
            _setup_picker_transform checkbox setup >/dev/null
            _setup_picker_render | grep "^action${delim}reinstall${delim}" | head -1
            ;;
        *) return 1 ;;
    esac
}
confirm_action() { return 0; }
install_one() { printf '%s:%s\n' "$1" "$FORCE" >> "$TEST_TMP/reinstall-log"; }
FORCE=0
cmd_reconfigure >/dev/null
assert_eq 'setup:1' "$(cat "$TEST_TMP/reinstall-log")" "deferred setup reinstall lost FORCE=1"
assert_eq 0 "$FORCE" "reinstall did not restore FORCE after deferred setup"

# A managed binary must win over a different executable earlier on PATH.
mkdir -p "$TEST_TMP/shadow-bin"
cat > "$HOME/.local/bin/starship" <<'EOF'
#!/usr/bin/env bash
echo 'starship 1.26.0'
EOF
cat > "$TEST_TMP/shadow-bin/starship" <<'EOF'
#!/usr/bin/env bash
echo 'starship 1.25.1'
EOF
chmod +x "$HOME/.local/bin/starship" "$TEST_TMP/shadow-bin/starship"
PATH="$TEST_TMP/shadow-bin:$PATH"

# shellcheck disable=SC1091
source "$ROOT/files/starship.sh"
curl() { echo '{"tag_name":"v1.26.0"}'; }
if starship_output=$(status); then starship_rc=0; else starship_rc=$?; fi
assert_eq 0 "$starship_rc" "managed Starship should be current"
[[ "$starship_output" == *"local=1.26.0 remote=1.26.0"* ]] \
    || fail "Starship status inspected the PATH shadow instead of the managed target: $starship_output"

cat > "$HOME/.local/bin/fzf-multicolumn" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --help ]]; then echo '--grid-span-prefix=STR'; else echo '0.74.0-multicolumn.2'; fi
EOF
cat > "$TEST_TMP/shadow-bin/fzf-multicolumn" <<'EOF'
#!/usr/bin/env bash
echo '0.73.0'
EOF
chmod +x "$HOME/.local/bin/fzf-multicolumn" "$TEST_TMP/shadow-bin/fzf-multicolumn"
# shellcheck disable=SC1091
source "$ROOT/files/fzf-multicolumn.sh"
_latest_tag() { echo 'v0.74.0-multicolumn.2'; }
if fzf_output=$(status); then fzf_rc=0; else fzf_rc=$?; fi
assert_eq 0 "$fzf_rc" "managed fzf-multicolumn should be current"
[[ "$fzf_output" == *"local=0.74.0-multicolumn.2"* ]] \
    || fail "fzf-multicolumn status inspected the PATH shadow: $fzf_output"

# ai-menu: a diverged private clone must report outdated and reset on update.
ai_remote="$TEST_TMP/ai-menu-remote.git"
ai_work="$TEST_TMP/ai-menu-work"
git init --bare --initial-branch=main "$ai_remote" >/dev/null
git init --initial-branch=main "$ai_work" >/dev/null
git -C "$ai_work" config user.name test
git -C "$ai_work" config user.email test@example.com
mkdir -p "$ai_work/files"
printf 'old payload\n' > "$ai_work/files/ai-menu"
git -C "$ai_work" add files/ai-menu
git -C "$ai_work" commit -m old >/dev/null
git -C "$ai_work" remote add origin "$ai_remote"
git -C "$ai_work" push -u origin main >/dev/null

STATE_DIR="$TEST_TMP/ai-menu-state"
AI_MENU_SRC_REPO="$ai_remote"
# shellcheck disable=SC1091
source "$ROOT/files/ai-menu.sh"
install >/dev/null

git -C "$SRC_CLONE" config user.name test
git -C "$SRC_CLONE" config user.email test@example.com
printf 'private diverged payload\n' > "$SRC_CLONE/files/ai-menu"
git -C "$SRC_CLONE" add files/ai-menu
git -C "$SRC_CLONE" commit -m private-diverge >/dev/null

printf 'new payload\n' > "$ai_work/files/ai-menu"
git -C "$ai_work" add files/ai-menu
git -C "$ai_work" commit -m new >/dev/null
git -C "$ai_work" push >/dev/null
if ai_status=$(status); then ai_status_rc=0; else ai_status_rc=$?; fi
assert_eq 1 "$ai_status_rc" "ai-menu status must detect a stale payload clone"
update >/dev/null
assert_eq "new payload" "$(cat "$PAYLOAD_TARGET")" "ai-menu update must install the remote payload"

echo "status consistency tests passed"
