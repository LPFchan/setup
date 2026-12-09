#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != Linux ]]; then
    echo "backup restic tests skipped (Linux-only module)"
    exit 0
fi

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

export BACKUP_SOURCE_ONLY=1
export BACKUP_TEST_MODE=1
export BACKUP_CONF_DIR="$TEST_TMP/etc/backup"
export BACKUP_STATE_DIR="$TEST_TMP/var/lib/backup"
export BACKUP_CACHE_DIR="$TEST_TMP/var/cache/backup"
export BACKUP_SYSTEMD_DIR="$TEST_TMP/systemd"
export SCHEDULE_BIN="$ROOT/bin/schedule"
export BACKUP_LOCK_FILE="$TEST_TMP/backup.lock"
export BACKUP_RECOVERY_DIR="$TEST_TMP/recovery"

# shellcheck disable=SC1091
source "$ROOT/bin/backup"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

mkdir -p "$TEST_TMP/home/.ssh" "$TEST_TMP/data" "$TEST_TMP/bin"
: > "$TEST_TMP/home/.ssh/id_ed25519"
: > "$TEST_TMP/home/.ssh/known_hosts"

# Legacy DSM SFTP repository path migration.
write_default_policy grimoire yeowool "$TEST_TMP/home"
sed -i 's|:/bak/grimoire-restic$|:/volume1/bak/grimoire-restic|' "$BACKUP_CONF_DIR/config"
write_default_policy grimoire yeowool "$TEST_TMP/home"
grep -qx 'RESTIC_REPOSITORY=sftp:yeowool@bingus.lost.plus:/bak/grimoire-restic' \
    "$BACKUP_CONF_DIR/config" || fail "legacy repository path was not migrated"

cat > "$BACKUP_CONF_DIR/config" <<EOF
RESTIC_REPOSITORY=sftp:yeowool@bingus.lost.plus:/bak/grimoire-restic
BACKUP_USER=$(id -un)
SFTP_IDENTITY=$TEST_TMP/home/.ssh/id_ed25519
SFTP_KNOWN_HOSTS=$TEST_TMP/home/.ssh/known_hosts
MAX_FILE_SIZE=20M
UPLOAD_LIMIT_KIB=30720
KEEP_DAILY=7
KEEP_WEEKLY=5
KEEP_MONTHLY=12
KEEP_YEARLY=3
EOF
load_config
if (verify_bingus_host_key) >/dev/null 2>&1; then
    fail "unconfirmed Bingus host key was accepted"
fi
ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMP/host-key"
awk '{print "bingus.lost.plus " $1 " " $2}' "$TEST_TMP/host-key.pub" \
    > "$TEST_TMP/home/.ssh/known_hosts"
verify_bingus_host_key

# Ubuntu's Restic package omits self-update and predates empty-password mode.
# Enabling must replace it with a checksum-verified official binary.
(
    export TEST_TMP
    mkdir -p "$TEST_TMP/restic-install" "$TEST_TMP/restic-old-bin"
    cat > "$TEST_TMP/restic-old-bin/restic" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --help ]]; then echo 'old restic help'
elif [[ "${1:-}" == self-update ]]; then touch "$TEST_TMP/self-update-called"; exit 1; fi
EOF
    cat > "$TEST_TMP/restic-old-bin/curl" <<'EOF'
#!/usr/bin/env bash
while (($#)); do
    case "$1" in
        --output) output="$2"; shift 2 ;;
        http*) printf '%s\n' "$1" > "$TEST_TMP/restic-download-url"; shift ;;
        *) shift ;;
    esac
done
printf '#!/usr/bin/env bash\n[[ "${1:-}" == --help ]] && echo --insecure-no-password\n' > "$output"
EOF
    printf '#!/usr/bin/env bash\ncat "${@: -1}"\n' > "$TEST_TMP/restic-old-bin/bzip2"
    printf '#!/usr/bin/env bash\ncat > "$TEST_TMP/restic-checksum-input"\n' > "$TEST_TMP/restic-old-bin/sha256sum"
    chmod +x "$TEST_TMP/restic-old-bin/"*
    export RESTIC_INSTALL_PATH="$TEST_TMP/restic-install/restic"
    export PATH="$TEST_TMP/restic-install:$TEST_TMP/restic-old-bin:/usr/bin:/bin"
    install_restic
    [[ -x "$RESTIC_INSTALL_PATH" ]] || fail "official Restic binary was not installed"
    grep -Eq '^[0-9a-f]{64}  ' "$TEST_TMP/restic-checksum-input" \
        || fail "Restic release checksum was not verified"
    [[ ! -e "$TEST_TMP/self-update-called" ]] \
        || fail "unsupported distro self-update path was used"
)

printf '%s\n' "$TEST_TMP/data" > "$BACKUP_CONF_DIR/sources"
printf '%s\n' '**/node_modules/**' > "$BACKUP_CONF_DIR/excludes"
truncate -s 21M "$TEST_TMP/data/large-model.bin"
printf '%s\n' "$TEST_TMP/data/large-model.bin" > "$BACKUP_CONF_DIR/large-whitelist"

mkdir -p "$TEST_TMP/data/python-app/.venv/bin" \
    "$TEST_TMP/data/node-app/node_modules" \
    "$TEST_TMP/data/rust-app" \
    "$TEST_TMP/data/.cache/huggingface/hub/models--example--model/refs"
cat > "$TEST_TMP/data/python-app/.venv/bin/python" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then echo "Python 3.12.1"; else echo "example-python-package==1.2.3"; fi
EOF
chmod +x "$TEST_TMP/data/python-app/.venv/bin/python"
printf '{}\n' > "$TEST_TMP/data/node-app/package.json"
printf '{"lockfileVersion":3}\n' > "$TEST_TMP/data/node-app/package-lock.json"
printf '[package]\nname="example"\nversion="0.1.0"\n' > "$TEST_TMP/data/rust-app/Cargo.toml"
printf 'version = 4\n' > "$TEST_TMP/data/rust-app/Cargo.lock"
printf '0123456789abcdef\n' > "$TEST_TMP/data/.cache/huggingface/hub/models--example--model/refs/main"

# Keep host-wide provenance probes sandboxed from live host daemons.
for host_cmd in apt-mark dpkg-query snap pipx docker lsblk systemctl; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/$host_cmd"
    chmod +x "$TEST_TMP/bin/$host_cmd"
done

cat > "$TEST_TMP/bin/restic" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TEST_LOG"
if [[ "${RESTIC_BLOCK_AUTOMATIC:-0}" == 1 && "$*" == *"--tag automatic"* ]]; then
    touch "$RESTIC_AUTOMATIC_STARTED"
    trap 'exit 130' INT
    trap 'exit 143' TERM
    while :; do sleep 1; done
fi
if [[ "${RESTIC_AUTOMATIC_RC:-0}" != 0 && "$*" == *"--tag automatic"* ]]; then
    exit "$RESTIC_AUTOMATIC_RC"
fi
EOF
chmod +x "$TEST_TMP/bin/restic"
export TEST_LOG="$TEST_TMP/restic.log"
PATH="$TEST_TMP/bin:$PATH"

run_backup

[[ $(wc -l < "$TEST_LOG") -eq 4 ]] || fail "expected 4 restic phases"
[[ $(sed -n '1s/.* \(backup\) .*/\1/p' "$TEST_LOG") == backup \
   && $(sed -n '2s/.* \(backup\) .*/\1/p' "$TEST_LOG") == backup \
   && $(sed -n '3s/.* \(forget\) .*/\1/p' "$TEST_LOG") == forget \
   && $(sed -n '4s/.* \(check\)$/\1/p' "$TEST_LOG") == check ]] \
    || fail "unexpected restic phase order"
grep -q -- '--exclude-larger-than 20M' "$TEST_LOG" || fail "automatic backup lacks size threshold"
grep -q -- '--one-file-system' "$TEST_LOG" || fail "backup can cross source filesystems"
grep -q -- '--tag large-whitelist' "$TEST_LOG" || fail "large whitelist was not backed up"
grep -q -- 'forget.*--keep-daily 7.*--keep-weekly 5.*--keep-monthly 12.*--keep-yearly 3.*--prune' \
    "$TEST_LOG" || fail "retention arguments are incomplete"
[[ $(grep -Fc -- "--cache-dir $BACKUP_CACHE_DIR" "$TEST_LOG") -eq 4 \
   && -d "$BACKUP_CACHE_DIR" && $(stat -c %a "$BACKUP_CACHE_DIR") == 700 ]] \
    || fail "explicit 700 cache directory not used for every Restic operation"
grep -q -- 'sftp.args=-i .*IdentitiesOnly=yes' "$TEST_LOG" && ! grep -q -- 'sftp.command=' "$TEST_LOG" \
    || fail "SFTP SSH options did not preserve Restic's default SSH command"
grep -q "$TEST_TMP/data/large-model.bin" "$BACKUP_STATE_DIR/provenance/large-files.tsv" \
    || fail "large-file provenance was not recorded"
grep -q 'example-python-package==1.2.3' "$BACKUP_STATE_DIR/provenance/environments/python/"*-pip-freeze.txt \
    && grep -Fq "$TEST_TMP/data/node-app" "$BACKUP_STATE_DIR/provenance/node-environments.tsv" \
    && grep -Fq "$TEST_TMP/data/rust-app" "$BACKUP_STATE_DIR/provenance/rust-projects.tsv" \
    && grep -q $'models\texample/model\tmain\t0123456789abcdef' "$BACKUP_STATE_DIR/provenance/huggingface-cache.tsv" \
    && [[ $(grep -c $'\texact\t' "$BACKUP_STATE_DIR/provenance/reconstruction-health.tsv") -ge 4 ]] \
    || fail "environment provenance or reconstruction grading incomplete"

# Exit 3 (unreadable source files) warns but still runs whitelist + maintenance.
: > "$TEST_LOG"
export RESTIC_AUTOMATIC_RC=3
run_backup 2> "$TEST_TMP/exit-three.stderr"
unset RESTIC_AUTOMATIC_RC
[[ $(wc -l < "$TEST_LOG") -eq 4 ]] || fail "exit 3 prevented backup maintenance"
grep -q 'completed with unreadable source files' "$TEST_TMP/exit-three.stderr" \
    || fail "exit 3 did not produce a warning"

# SIGTERM during in-flight backup exits 143 without launching later phases.
: > "$TEST_LOG"
export RESTIC_BLOCK_AUTOMATIC=1
export RESTIC_AUTOMATIC_STARTED="$TEST_TMP/restic-automatic-started"
rm -f "$RESTIC_AUTOMATIC_STARTED"
setsid env -u BACKUP_SOURCE_ONLY "$ROOT/bin/backup" run \
    > "$TEST_TMP/interrupted.stdout" 2> "$TEST_TMP/interrupted.stderr" &
signal_pid=$!
for _ in {1..600}; do
    [[ -e "$RESTIC_AUTOMATIC_STARTED" ]] && break
    sleep 0.05
done
if [[ ! -e "$RESTIC_AUTOMATIC_STARTED" ]]; then
    kill -TERM -- "-$signal_pid" 2>/dev/null || true
    wait "$signal_pid" 2>/dev/null || true
    fail "automatic snapshot did not start for signal test"
fi
kill -TERM -- "-$signal_pid"
signal_rc=0
wait "$signal_pid" || signal_rc=$?
unset RESTIC_BLOCK_AUTOMATIC RESTIC_AUTOMATIC_STARTED
[[ $signal_rc -eq 143 && $(wc -l < "$TEST_LOG") -eq 1 ]] \
    || fail "signal cancellation returned $signal_rc or launched later phases"

# Restore uses disk-backed recovery directory and explicit cache dir.
: > "$TEST_LOG"
cmd_restore latest
grep -Fq "restore latest --target $BACKUP_RECOVERY_DIR/" "$TEST_LOG" \
    && grep -Fq -- "--cache-dir $BACKUP_CACHE_DIR" "$TEST_LOG" \
    || fail "restore did not target recovery directory with explicit cache"

# Systemd generation removes legacy units; enable preparation never stops active
# backup.service while full disable does; legacy reset runs after daemon-reload.
mkdir -p "$BACKUP_SYSTEMD_DIR/timers.target.wants"
touch "$BACKUP_SYSTEMD_DIR/backup-daily.service" "$BACKUP_SYSTEMD_DIR/backup-daily.timer" \
    "$BACKUP_SYSTEMD_DIR/backup-weekly.service" "$BACKUP_SYSTEMD_DIR/backup-weekly.timer"
write_systemd_units /home/yeowool/.local/bin/backup grimoire
[[ $(find "$BACKUP_SYSTEMD_DIR" -maxdepth 1 -type f -printf '%f\n' | sort) == $'backup.service\nbackup.timer' ]] \
    || fail "systemd generation did not clean up legacy units"

SYSTEMCTL_LOG="$TEST_TMP/systemctl.log"
ln -s ../backup-daily.timer "$BACKUP_SYSTEMD_DIR/timers.target.wants/backup-daily.timer"
ln -s ../backup-weekly.timer "$BACKUP_SYSTEMD_DIR/timers.target.wants/backup-weekly.timer"
systemctl() {
    printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
    [[ "$*" != 'disable backup-daily.timer' ]]
}
prepare_backup_units
for timer in backup.timer backup-daily.timer backup-weekly.timer; do
    grep -qx "disable $timer" "$SYSTEMCTL_LOG" || fail "prepare did not disable $timer"
done
[[ ! -L "$BACKUP_SYSTEMD_DIR/timers.target.wants/backup-daily.timer" \
   && ! -L "$BACKUP_SYSTEMD_DIR/timers.target.wants/backup-weekly.timer" ]] \
    || fail "dangling legacy enablement links survived preparation"
! grep -qE '(^| )backup\.service($| )' "$SYSTEMCTL_LOG" \
    || fail "enable preparation stopped the active backup service"

: > "$SYSTEMCTL_LOG"
stop_backup_units
grep -q '^stop --no-block backup.service$' "$SYSTEMCTL_LOG" \
    || fail "full disable did not stop active backup service"

: > "$SYSTEMCTL_LOG"
reload_and_reset_legacy_units
[[ $(sed -n '1p' "$SYSTEMCTL_LOG") == daemon-reload \
   && $(grep -c '^reset-failed ' "$SYSTEMCTL_LOG") -eq 4 ]] \
    || fail "legacy failed-state cleanup did not reload then reset exactly 4 legacy units"
! grep -qx 'reset-failed' "$SYSTEMCTL_LOG" \
    && ! grep -qE '^reset-failed backup\.service$' "$SYSTEMCTL_LOG" \
    || fail "legacy failed-state cleanup reset non-legacy failures"
unset -f systemctl

echo "ok"
