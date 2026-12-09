#!/usr/bin/env zsh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" XDG_STATE_HOME="$TMP/state" SETUP_SOURCE_ONLY=1
mkdir -p "$HOME/.local/bin" "$XDG_STATE_HOME/setup"
# shellcheck disable=SC1091
source "$ROOT/bin/setup"

fail() { echo "FAIL: $*" >&2; exit 1; }
managed_picker() { echo fake-picker; }
fetch_manifest() { printf '# module\ttarget\tmode\tsource\n' > "$MANIFEST_FILE"; }
fetch_checksums() { :; }
fake-picker() { cat >/dev/null; return 1; }
cmd_reconfigure
confirm_action() { return 0; }
normalize_block_order() { :; }

# toolonly is an installed tool, never an actionable service. In a mixed
# selection it must not create an Enable candidate that suppresses Disable for
# an actually active service.
snapshot=(
  "toolonly"$'\t''~/.local/bin/toolonly'$'\t''0755'$'\t''bin/toolonly'$'\t''current'$'\t''1'$'\t''0'$'\t''0'$'\t''tool'
  "backup"$'\t''~/.local/bin/backup'$'\t''0755'$'\t''bin/backup'$'\t''current'$'\t''1'$'\t''1'$'\t''1'$'\t''active'
)
selected_modules=(toolonly backup)
[[ $(eligible_count enable) -eq 0 ]] || fail "toolonly tool became enable-eligible"
[[ $(eligible_count disable) -eq 1 ]] || fail "active service was not disable-eligible"

# A failed dependency fails the picker install, and setup always installs last
# because installing it execs the new CLI.
snapshot=(
  "setup"$'\t''~/setup'$'\t''0755'$'\t''x'$'\t''uninstalled'$'\t''0'$'\t''0'$'\t''0'$'\t''x'
  "app"$'\t''~/app'$'\t''0755'$'\t''x'$'\t''uninstalled'$'\t''0'$'\t''0'$'\t''0'$'\t''x'
)
selected_modules=(setup app)
printf 'fail\t~/fail\t0755\tx\nsetup\t~/setup\t0755\tx\napp\t~/app\t0755\tx\n' >> "$MANIFEST_FILE"
printf 'app\tfail\n' > "$REQUIRES_FILE"
install_one() { echo "installing $1"; [[ "$1" != fail ]]; }
if output=$(
    is_service_module() { [[ "$1" == app ]]; }
    module_service_unit() { echo app.service; }
    module_service_transition() { echo "enabling $2"; }
    run_module_action install 2>&1
); then rc=0; else rc=$?; fi
[[ $rc -ne 0 ]] || fail "dependency failure returned success: $output"
[[ "$output" == *'enabling app'*'installing setup'* ]] || fail "setup was installed before services were enabled: $output"
[[ "$output" == *'Install: attempted=3 succeeded=2 failed=1 skipped=0'* ]] || fail "dependency summary mismatch: $output"
[[ "${output##*installing }" == setup* ]] || fail "setup was not installed last: $output"
rm -f "$REQUIRES_FILE"

# A dependency that cannot be resolved fails the whole picker install.
snapshot=("app"$'\t''~/app'$'\t''0755'$'\t''x'$'\t''uninstalled'$'\t''0'$'\t''0'$'\t''0'$'\t''x')
selected_modules=(app)
printf 'app\tghost\n' > "$REQUIRES_FILE"
if output=$(run_module_action install 2>&1); then rc=0; else rc=$?; fi
[[ $rc -ne 0 && "$output" == *'failed=1'* ]] || fail "unresolvable dependency reported success: $output"
rm -f "$REQUIRES_FILE"

# A nominally successful uninstall that retains a locally modified file counts
# as failed, while another selected module still proceeds.
touch "$HOME/fail" "$HOME/ok"
snapshot=(
  "fail"$'\t''~/fail'$'\t''0755'$'\t''x'$'\t''modified'$'\t''1'$'\t''0'$'\t''0'$'\t''x'
  "ok"$'\t''~/ok'$'\t''0755'$'\t''x'$'\t''current'$'\t''1'$'\t''0'$'\t''0'$'\t''x'
)
selected_modules=(fail ok)
uninstall_one() { [[ "$1" == ok ]] && rm -f "$HOME/ok"; return 0; }
if output=$(run_module_action uninstall 2>&1); then rc=0; else rc=$?; fi
[[ $rc -ne 0 && "$output" == *'Uninstall: attempted=2 succeeded=1 failed=1 skipped=0'* ]] \
    || fail "retained modified file was not counted as failed uninstall: $output"

# Service failures that return 0 without changing active state still fail.
snapshot=(
  "fail"$'\t''~/fail'$'\t''0755'$'\t''x'$'\t''current'$'\t''1'$'\t''1'$'\t''0'$'\t''x'
  "ok"$'\t''~/ok'$'\t''0755'$'\t''x'$'\t''current'$'\t''1'$'\t''1'$'\t''0'$'\t''x'
)
selected_modules=(fail ok)
USER_SERVICE_MODULES='fail ok'
module_enable_cmd() { echo "service_result $1"; }
service_result() { return 0; }
module_is_active() { [[ "$1" == ok ]]; }
if output=$(run_service_action enable 2>&1); then rc=0; else rc=$?; fi
[[ $rc -ne 0 && "$output" == *'Enable: attempted=2 succeeded=1 failed=1 skipped=0'* && "$output" == *'Failed: enable fail'* ]] \
    || fail "zero-return/no-state-change service failure was masked: $output"

# cmd_reconfigure remembers an action failure across redraw/refresh and returns
# it only after the picker exits (Esc/abort).
fetch_manifest() {
    cat > "$MANIFEST_FILE" <<'EOF'
# module	target	mode	source
fail	~/fail	0755	x
EOF
}
file_status_fields() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$HOME/fail" uninstalled 'not installed' - x 0 x; }
fetch_checksums() { :; }
printf '0\n' > "$TMP/picker-count"
fake-picker() {
    cat >/dev/null
    local n=$(( $(cat "$TMP/picker-count") + 1 )) d=$'\x1f'
    printf '%s\n' "$n" > "$TMP/picker-count"
    case "$n" in
      1)
          _setup_picker_transform checkbox fail >/dev/null
          printf 'action%sinstall%sInstall 1\n' "$d" "$d"
          ;;
      *) return 1 ;;
    esac
}
install_one() { return 1; }
if cmd_reconfigure >/dev/null 2>&1; then rc=0; else rc=$?; fi
[[ $rc -ne 0 ]] || fail "failed action followed by Esc returned success"

echo "action outcome tests passed"
