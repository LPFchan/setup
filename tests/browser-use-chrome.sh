#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export XDG_STATE_HOME="$TEST_TMP/state"
export BROWSER_USE_SYSTEMD_DIR="$HOME/.config/systemd/user"
export BROWSER_USE_PROFILE_DIR="$HOME/.local/state/browser-use/chromium"
export BROWSER_USE_CHROMIUM_BIN="$TEST_TMP/chromium"
export BROWSER_USE_XVFB_RUN="$TEST_TMP/xvfb-run"
mkdir -p "$HOME" "$TEST_TMP/bin"
touch "$BROWSER_USE_CHROMIUM_BIN" "$BROWSER_USE_XVFB_RUN"
chmod +x "$BROWSER_USE_CHROMIUM_BIN" "$BROWSER_USE_XVFB_RUN"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/systemctl"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/bin/curl"
chmod +x "$TEST_TMP/bin/systemctl" "$TEST_TMP/bin/curl"
export PATH="$TEST_TMP/bin:$PATH"

UNIT="$BROWSER_USE_SYSTEMD_DIR/browser-use-chrome.service"
zsh -c "source '$ROOT/lib/script-helpers.sh'; source '$ROOT/files/browser-use-chrome.sh'; install; status >/dev/null; cp '$UNIT' '$TEST_TMP/unit.snapshot'; uninstall" >/dev/null

# CDP exposes --remote-allow-origins=* / --no-sandbox, so it must bind loopback only.
grep -Fq -- '--remote-debugging-address=127.0.0.1' "$TEST_TMP/unit.snapshot" \
    || { echo "FAIL: CDP unit does not bind loopback only" >&2; exit 1; }
[[ ! -e "$UNIT" ]] || { echo "FAIL: unit survived uninstall" >&2; exit 1; }

echo "browser-use-chrome tests passed"
