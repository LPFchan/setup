#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Linux ]]; then
    echo "system-updates tests skipped (Linux-only module)"
    exit 0
fi
REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

fail() { echo "system-updates test failed: $*" >&2; exit 1; }
assert_file() { [[ -f "$1" ]] || fail "missing file $1"; }
assert_absent() { [[ ! -e "$1" && ! -L "$1" ]] || fail "unexpected path $1"; }
assert_contains() { grep -Fq -- "$2" "$1" || fail "$1 lacks: $2"; }

FIXTURE="$TEST_TMP/fixture"
FAKE_BIN="$TEST_TMP/bin"
mkdir -p "$FIXTURE/etc" "$FIXTURE/etc/systemd/system" "$FIXTURE/etc/apt/apt.conf.d" \
    "$FIXTURE/var/lib/system-updates" "$FIXTURE/run/lock" "$FIXTURE/usr/local/libexec" \
    "$TEST_TMP/sysstate" "$FAKE_BIN"
LOG="$TEST_TMP/commands.log"
: > "$LOG"
export STUB_LOG="$LOG" STUB_STATE="$TEST_TMP/sysstate" STUB_SYSTEMD_DIR="$FIXTURE/etc/systemd/system"
export SCHEDULE_BIN="$REPO_ROOT/bin/schedule"

cat > "$FAKE_BIN/systemctl" <<'STUB'
#!/usr/bin/env bash
set -e
printf 'systemctl %s\n' "$*" >> "$STUB_LOG"
cmd=${1:-}; shift || true
case "$cmd" in
 cat) [[ -f "$STUB_SYSTEMD_DIR/$1" || -f "$STUB_STATE/$1.exists" ]] ;;
 is-enabled) cat "$STUB_STATE/$1.enabled" 2>/dev/null || { echo disabled; exit 1; } ;;
 is-active) cat "$STUB_STATE/$1.active" 2>/dev/null || { echo inactive; exit 3; } ;;
 show) echo 'Thu 2026-07-30 07:00:00 UTC' ;;
 daemon-reload|reboot) : ;;
 enable)
   now=0; runtime=0
   while [[ ${1:-} == -* ]]; do [[ $1 == --now ]] && now=1; [[ $1 == --runtime ]] && runtime=1; shift; done
   if [[ " $* " == *' system-updates.timer '* ]]; then
     if [[ ${STUB_FAIL_ENABLE:-0} == 1 ]]; then exit 1; fi
     if [[ ${STUB_FAIL_ENABLE:-0} == once && ! -e "$STUB_STATE/enable-failed-once" ]]; then
       touch "$STUB_STATE/enable-failed-once"
       exit 1
     fi
   fi
   for unit in "$@"; do [[ $runtime == 1 ]] && echo enabled-runtime > "$STUB_STATE/$unit.enabled" || echo enabled > "$STUB_STATE/$unit.enabled"; [[ $now == 1 ]] && echo active > "$STUB_STATE/$unit.active" || true; done ;;
 disable)
   now=0; runtime=0
   while [[ ${1:-} == -* ]]; do [[ $1 == --now ]] && now=1; [[ $1 == --runtime ]] && runtime=1; shift; done
   for unit in "$@"; do echo disabled > "$STUB_STATE/$unit.enabled"; [[ $now == 1 ]] && echo inactive > "$STUB_STATE/$unit.active" || true; done ;;
 start) for unit in "$@"; do echo active > "$STUB_STATE/$unit.active"; done ;;
 stop) for unit in "$@"; do echo inactive > "$STUB_STATE/$unit.active"; done ;;
 *) : ;;
esac
STUB
cat > "$FAKE_BIN/apt-get" <<'STUB'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >> "$STUB_LOG"
exit "${STUB_APT_RC:-0}"
STUB
cat > "$FAKE_BIN/apt-config" <<'STUB'
#!/usr/bin/env bash
printf 'apt-config %s\n' "$*" >> "$STUB_LOG"
if grep -q 'Automatic-Reboot "false"' "$STUB_APT_CONF/99-system-updates" 2>/dev/null; then echo "value='false'"; else echo "value='true'"; fi
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/unattended-upgrade"
cat > "$FAKE_BIN/dnf" <<'STUB'
#!/usr/bin/env bash
printf 'dnf %s\n' "$*" >> "$STUB_LOG"
if [[ $* == *needs-restarting* ]]; then
  [[ ${STUB_DNF_CAPABLE:-1} == 1 ]] || exit 2
  [[ $* == *--help* ]] && { echo '  -r, --reboothint'; exit 0; }
  exit "${STUB_DNF_REBOOT_RC:-0}"
fi
exit "${STUB_DNF_RC:-0}"
STUB
printf '#!/usr/bin/env bash\nexit "${STUB_FLOCK_RC:-0}"\n' > "$FAKE_BIN/flock"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKE_BIN/loginctl"
cat > "$FAKE_BIN/miniharness" <<'STUB'
#!/usr/bin/env bash
printf 'miniharness %s\n' "$*" >> "$STUB_LOG"
case "${STUB_ADVICE:-reboot}" in
  reboot)  printf '{"output":"{\\"decision\\": \\"reboot\\", \\"reason\\": \\"nothing is running\\"}","session_id":"s1"}\n' ;;
  hold)    printf '{"output":"{\\"decision\\": \\"hold\\", \\"reason\\": \\"a training run is 6 hours in\\"}","session_id":"s1"}\n' ;;
  garbage) printf 'not an envelope at all\n' ;;
  timeout) exit 124 ;;
esac
exit 0
STUB
cat > "$FAKE_BIN/hermes" <<'STUB'
#!/usr/bin/env bash
printf 'hermes %s\n' "$*" >> "$STUB_LOG"
exit "${STUB_HERMES_RC:-0}"
STUB
printf '#!/usr/bin/env bash\nshift\nexec "$@"\n' > "$FAKE_BIN/timeout"
cat > "$FAKE_BIN/runuser" <<'STUB'
#!/usr/bin/env bash
printf 'runuser %s\n' "$*" >> "$STUB_LOG"
while [[ ${1:-} == -* || ${1:-} == "$STUB_OPERATOR" ]]; do
  [[ ${1:-} == "--" ]] && { shift; break; }
  shift
done
exec "$@"
STUB
chmod +x "$FAKE_BIN"/*
export PATH="$FAKE_BIN:/usr/bin:/bin"
export SYSTEM_UPDATES_ROOT="$FIXTURE" SYSTEM_UPDATES_TEST_MODE=1 SYSTEM_UPDATES_SOURCE_ONLY=1
export SYSTEM_UPDATES_SELF_PATH="$REPO_ROOT/bin/system-updates" STUB_APT_CONF="$FIXTURE/etc/apt/apt.conf.d"
# shellcheck disable=SC1090
source "$REPO_ROOT/bin/system-updates"

# Distro selection and capability gating before installing artifacts.
printf 'ID=ubuntu\nID_LIKE=debian\n' > "$FIXTURE/etc/os-release"
[[ $(family_backend) == apt ]] || fail 'Ubuntu did not select Apt'
printf 'ID=fedora\nID_LIKE="rhel fedora"\n' > "$FIXTURE/etc/os-release"
[[ $(family_backend) == dnf ]] || fail 'Fedora did not select DNF'
STUB_DNF_CAPABLE=0; export STUB_DNF_CAPABLE
if (cmd_enable >/dev/null 2>&1); then fail 'capability-deficient DNF enable succeeded'; fi
assert_absent "$ROOT_COPY"; assert_absent "$UPDATE_TIMER"; assert_absent "$REBOOT_TIMER"
STUB_DNF_CAPABLE=1; export STUB_DNF_CAPABLE
printf 'ID=arch\n' > "$FIXTURE/etc/os-release"
if (cmd_enable >/dev/null 2>&1); then fail 'unsupported enable reported success'; fi
assert_absent "$ROOT_COPY"; assert_absent "$UPDATE_TIMER"

# Apt lifecycle: enable, root-copy semantics, native timer displacement &
# failed re-enable preservation, run, and idempotent disable restoring native timer.
printf 'ID=ubuntu\nID_LIKE=debian\n' > "$FIXTURE/etc/os-release"
printf '%s\n' "$APT_LEGACY_CONTENT" > "$APT_LEGACY"
touch "$STUB_STATE/apt-daily-upgrade.timer.exists"
echo enabled > "$STUB_STATE/apt-daily-upgrade.timer.enabled"
echo active > "$STUB_STATE/apt-daily-upgrade.timer.active"
: > "$LOG"
cmd_enable >/dev/null
assert_file "$ROOT_COPY"
[[ ! -L "$ROOT_COPY" && $(stat -c %a "$ROOT_COPY") == 755 ]] || fail 'root copy is symlinked or wrong mode'
cmp -s "$ROOT_COPY" "$REPO_ROOT/bin/system-updates" || fail 'root copy differs from module source'
assert_file "$APT_CONFIG"; assert_absent "$APT_LEGACY"
apt_effective_reboot_false || fail 'effective Apt Automatic-Reboot is not false'
assert_contains "$TIMER_STATE_FILE" $'apt-daily-upgrade.timer\tenabled\tactive'
[[ $(cat "$STUB_STATE/apt-daily-upgrade.timer.enabled") == disabled \
   && $(cat "$STUB_STATE/apt-daily-upgrade.timer.active") == inactive ]] || fail 'native Apt timer left active'
! grep -q 'apt-daily.timer' "$LOG" || fail 'metadata-only Apt timer was changed'

# Re-enable and failed refresh preserve displaced native timer state.
cmd_enable >/dev/null
rm -f "$STUB_STATE/enable-failed-once"
STUB_FAIL_ENABLE=once; export STUB_FAIL_ENABLE
if (cmd_enable >/dev/null 2>&1); then fail 'failed re-enable unexpectedly succeeded'; fi
STUB_FAIL_ENABLE=0; export STUB_FAIL_ENABLE
[[ $(cat "$STUB_STATE/system-updates.timer.enabled") == enabled \
   && $(cat "$STUB_STATE/apt-daily-upgrade.timer.enabled") == disabled ]] \
    || fail 'failed re-enable did not preserve module/native timer states'

: > "$LOG"; cmd_run
assert_contains "$LOG" 'apt-get update'
assert_contains "$LOG" 'full-upgrade'
assert_contains "$LAST_RUN_FILE" $'result\tsuccess'

cmd_disable >/dev/null
assert_absent "$ROOT_COPY"; assert_absent "$APT_CONFIG"; assert_absent "$UPDATE_TIMER"; assert_absent "$REBOOT_TIMER"
[[ $(cat "$STUB_STATE/apt-daily-upgrade.timer.enabled") == enabled \
   && $(cat "$STUB_STATE/apt-daily-upgrade.timer.active") == active ]] || fail 'native Apt timer not restored'
cmd_disable >/dev/null

# A divergent legacy file survives enable.
printf '%s\n' "$APT_LEGACY_CONTENT" '# administrator edit' > "$APT_LEGACY"
cmd_enable >/dev/null 2>&1
assert_file "$APT_LEGACY"
cmd_disable >/dev/null

# DNF update, reboot probe, lock contention, and lock-file symlink defense.
printf 'ID=fedora\nID_LIKE=fedora\n' > "$FIXTURE/etc/os-release"
mkdir -p "$STATE_DIR"; printf 'dnf\n' > "$BACKEND_FILE"
: > "$LOG"; STUB_DNF_RC=0 STUB_FLOCK_RC=0; export STUB_DNF_RC STUB_FLOCK_RC
cmd_run
assert_contains "$LOG" 'dnf -y --refresh upgrade'
STUB_DNF_REBOOT_RC=1; export STUB_DNF_REBOOT_RC
reboot_required dnf || fail 'DNF reboot-required rc=1 not recognized'
STUB_DNF_REBOOT_RC=0; export STUB_DNF_REBOOT_RC
! reboot_required dnf || fail 'DNF reboot-required rc=0 misread'

: > "$LOG"; STUB_FLOCK_RC=1; export STUB_FLOCK_RC
if (cmd_run >/dev/null 2>&1); then fail 'update lock contention succeeded'; fi
assert_contains "$LAST_RUN_FILE" $'result\tcontention'
! grep -q '^dnf .*upgrade' "$LOG" || fail 'package manager ran despite lock contention'
STUB_FLOCK_RC=0; export STUB_FLOCK_RC

rm -f "$LOCK_FILE"
printf 'lock target\n' > "$TEST_TMP/lock-target"
ln -s "$TEST_TMP/lock-target" "$LOCK_FILE"
if (cmd_run >/dev/null 2>&1); then fail 'lock-file symlink was accepted'; fi
[[ $(cat "$TEST_TMP/lock-target") == 'lock target' ]] || fail 'lock symlink target was modified'
rm -f "$LOCK_FILE"

# enable refuses when advisor tooling is absent.
mv "$FAKE_BIN/miniharness" "$TEST_TMP/miniharness.hidden"
if (cmd_enable >/dev/null 2>&1); then fail 'enable succeeded without miniharness'; fi
mv "$TEST_TMP/miniharness.hidden" "$FAKE_BIN/miniharness"

# The 07:00 check asks the advisor; only an explicit "reboot" verdict reboots.
mkdir -p "$STATE_DIR"
printf '%s\n' "$(id -un)" > "$OPERATOR_FILE"
printf 'miniharness\t%s\nhermes\t%s\n' "$FAKE_BIN/miniharness" "$FAKE_BIN/hermes" > "$TOOLING_FILE"
printf 'advisor prompt fixture\n' > "$ADVISOR_PROMPT"
export STUB_OPERATOR="$(id -un)"
STUB_DNF_REBOOT_RC=1; export STUB_DNF_REBOOT_RC

STUB_ADVICE=reboot; export STUB_ADVICE
: > "$LOG"; rm -f "$LAST_ADVICE_FILE"; cmd_reboot_check >/dev/null
assert_contains "$LOG" 'systemctl reboot'
assert_contains "$LOG" "hermes send"
assert_contains "$LOG" "--session-dir $STATE_DIR/sessions"
assert_contains "$LAST_ADVICE_FILE" $'decision\treboot'

STUB_ADVICE=hold STUB_HERMES_RC=1; export STUB_ADVICE STUB_HERMES_RC
: > "$LOG"; cmd_reboot_check >/dev/null || fail 'a failed telegram alert failed the check'
! grep -q 'systemctl reboot' "$LOG" || fail 'hold verdict rebooted anyway'
assert_contains "$LAST_ADVICE_FILE" $'decision\thold'
[[ $(cat "$HOLD_COUNT_FILE") == 1 ]] || fail 'hold was not counted'
STUB_HERMES_RC=0; export STUB_HERMES_RC

# Malformed output and timeout both hold and alert as unavailable.
for advice in garbage timeout; do
  STUB_ADVICE=$advice; export STUB_ADVICE
  : > "$LOG"; cmd_reboot_check >/dev/null
  ! grep -q 'systemctl reboot' "$LOG" || fail "advisor '$advice' rebooted instead of holding"
  grep -q 'hermes send' "$LOG" || fail "advisor '$advice' did not alert"
done
assert_contains "$LAST_ADVICE_FILE" $'decision\tunavailable'

# Missing advisor tooling holds rather than rebooting.
mv "$TOOLING_FILE" "$TOOLING_FILE.bak"
STUB_ADVICE=reboot; export STUB_ADVICE
: > "$LOG"; cmd_reboot_check >/dev/null
! grep -q 'systemctl reboot' "$LOG" || fail 'missing advisor tooling rebooted anyway'
mv "$TOOLING_FILE.bak" "$TOOLING_FILE"

# No reboot required or active update lock suppresses advisor and reboot.
STUB_DNF_REBOOT_RC=0; export STUB_DNF_REBOOT_RC
: > "$LOG"; cmd_reboot_check >/dev/null
! grep -q 'miniharness' "$LOG" || fail 'advisor ran when no reboot was required'
STUB_DNF_REBOOT_RC=1 STUB_FLOCK_RC=1; export STUB_DNF_REBOOT_RC STUB_FLOCK_RC
: > "$LOG"; cmd_reboot_check >/dev/null
! grep -qE 'systemctl reboot|miniharness' "$LOG" || fail 'active update did not suppress reboot check'
STUB_FLOCK_RC=0; export STUB_FLOCK_RC

# Mid-enable systemctl failure rolls back artifacts and restores native timer state.
rm -rf "$FIXTURE/etc/systemd/system" "$FIXTURE/usr/local/libexec" "$FIXTURE/var/lib/system-updates" "$FIXTURE/etc/apt/apt.conf.d"
mkdir -p "$FIXTURE/etc/systemd/system" "$FIXTURE/usr/local/libexec" "$FIXTURE/var/lib/system-updates" "$FIXTURE/etc/apt/apt.conf.d"
printf 'ID=ubuntu\nID_LIKE=debian\n' > "$FIXTURE/etc/os-release"
touch "$STUB_STATE/apt-daily-upgrade.timer.exists"
echo enabled > "$STUB_STATE/apt-daily-upgrade.timer.enabled"; echo active > "$STUB_STATE/apt-daily-upgrade.timer.active"
STUB_FAIL_ENABLE=1; export STUB_FAIL_ENABLE
if (cmd_enable >/dev/null 2>&1); then fail 'partial enable unexpectedly succeeded'; fi
assert_absent "$ROOT_COPY"; assert_absent "$APT_CONFIG"; assert_absent "$UPDATE_TIMER"; assert_absent "$REBOOT_TIMER"
[[ $(cat "$STUB_STATE/apt-daily-upgrade.timer.enabled") == enabled \
   && $(cat "$STUB_STATE/apt-daily-upgrade.timer.active") == active ]] || fail 'rollback did not restore native timer'
STUB_FAIL_ENABLE=0; export STUB_FAIL_ENABLE

# Enable refuses to execute through or replace a symlink at the privileged copy path.
printf 'do not replace\n' > "$TEST_TMP/symlink-target"
ln -s "$TEST_TMP/symlink-target" "$ROOT_COPY"
if (cmd_enable >/dev/null 2>&1); then fail 'root-copy symlink was accepted'; fi
[[ -L "$ROOT_COPY" && $(cat "$TEST_TMP/symlink-target") == 'do not replace' ]] \
    || fail 'root-copy symlink was not preserved untouched'
rm -f "$ROOT_COPY"

echo 'system-updates tests passed'
