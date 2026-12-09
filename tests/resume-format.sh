#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export XDG_DATA_HOME="$HOME/.local/share"
export TEST_TMP
FAKE_BIN="$TEST_TMP/bin"
mkdir -p "$HOME/.codex/sessions" "$FAKE_BIN"

fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$FAKE_BIN/fzf" <<'EOF'
#!/usr/bin/env bash
touch "$TEST_TMP/fzf-started"
cat > "$TEST_TMP/fzf-input"
exit 1
EOF
cat > "$FAKE_BIN/codex" <<'EOF'
#!/usr/bin/env bash
touch "$TEST_TMP/unexpected-dispatch"
EOF
cat > "$FAKE_BIN/find" <<'EOF'
#!/usr/bin/env bash
for _ in {1..100}; do [[ -e "$TEST_TMP/fzf-started" ]] && break; sleep 0.02; done
[[ -e "$TEST_TMP/fzf-started" ]] || printf 'fzf did not start before scan emitted data\n' > "$TEST_TMP/async-failure"
exec /usr/bin/find "$@"
EOF
chmod +x "$FAKE_BIN/fzf" "$FAKE_BIN/codex" "$FAKE_BIN/find"
export PATH="$FAKE_BIN:$PATH"

session="$HOME/.codex/sessions/rollout-2024-07-03T18-46-40-test-session.jsonl"
cat > "$session" <<'EOF'
{"type":"session_meta","payload":{"source":"cli","thread_source":"","cwd":"/tmp/project"}}
{"type":"response_item","role":"user","payload":{"content":[{"type":"input_text","text":"Fix timestamp display"}]}}
EOF
touch -t 202407031846.40 "$session"

programmatic_session="$HOME/.codex/sessions/rollout-2024-07-03T18-47-40-programmatic-session.jsonl"
cat > "$programmatic_session" <<'EOF'
{"type":"session_meta","payload":{"source":"exec","thread_source":"","cwd":"/tmp/project"}}
{"type":"response_item","role":"user","payload":{"content":[{"type":"input_text","text":"Programmatic Codex run"}}]}}
EOF
touch -t 202407031847.40 "$programmatic_session"

# Picker error fails without dispatching; scan starts asynchronously after fzf;
# timestamps format from epoch; programmatic Codex exec sessions are filtered out.
! "$ROOT/files/resume" >/dev/null 2>"$TEST_TMP/stderr" || fail "picker failure should fail resume"
[[ ! -e "$TEST_TMP/unexpected-dispatch" ]] || fail "picker failure dispatched a harness"
[[ ! -e "$TEST_TMP/async-failure" ]] || fail "$(cat "$TEST_TMP/async-failure")"
row=$(cat "$TEST_TMP/fzf-input")
[[ "$row" == 07/03\ 18:46* && "$row" != *"??/?? ??:??"* && "$row" == *"Fix timestamp display"* ]] \
    || fail "bad Codex row formatting: $row"
[[ "$row" != *"Programmatic Codex run"* ]] || fail "programmatic Codex exec session leaked into picker"

# Fallback to fzf-multicolumn when fzf is absent, and exit 130 cancel succeeds quietly.
jq_bin=$(command -v jq)
rm -f "$FAKE_BIN/fzf"
ln -s "$jq_bin" "$FAKE_BIN/jq"
NOFZF_BIN="$TEST_TMP/nofzf-bin"
mkdir -p "$NOFZF_BIN"
for dir in /usr/bin /bin; do
    [[ -d "$dir" ]] || continue
    for path in "$dir"/*; do
        name=${path##*/}
        [[ "$name" == fzf || -e "$NOFZF_BIN/$name" ]] || ln -s "$path" "$NOFZF_BIN/$name"
    done
done
cat > "$FAKE_BIN/fzf-multicolumn" <<EOF
#!/usr/bin/env bash
touch "$TEST_TMP/fzf-multicolumn-started"
cat >/dev/null
exit 130
EOF
chmod +x "$FAKE_BIN/fzf-multicolumn"
PATH="$FAKE_BIN:$NOFZF_BIN" "$ROOT/files/resume" >"$TEST_TMP/stdout" 2>"$TEST_TMP/stderr" \
    || fail "fzf-multicolumn cancellation should exit 0"
[[ -e "$TEST_TMP/fzf-multicolumn-started" && ! -s "$TEST_TMP/stdout" && ! -s "$TEST_TMP/stderr" ]] \
    || fail "fzf-multicolumn fallback or quiet cancellation failed"
rm -f "$FAKE_BIN/fzf-multicolumn" "$FAKE_BIN/jq"

# Reusable harness stubs and picker driver for multi-harness parser + dispatch checks.
cat > "$FAKE_BIN/fzf" <<'EOF'
#!/usr/bin/env bash
selection=$(cat)
printf '%s\n' "$selection" > "$TEST_TMP/listing"
printf '%s\n' "$selection" | grep -F -- "$PICK_PATTERN" | head -1
EOF
cat > "$FAKE_BIN/tmux" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$TEST_TMP/tmux-args"
exit 1
EOF
for h in codex opencodex hermes muse opencode; do
    cat > "$FAKE_BIN/$h" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$PWD" "$0" "$@" > "$TEST_TMP/dispatch-args"
EOF
    chmod +x "$FAKE_BIN/$h"
done
mkdir -p "$HOME/.kimi-code/bin"
cat > "$HOME/.kimi-code/bin/kimi" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$PWD" "$0" "$@" > "$TEST_TMP/dispatch-args"
EOF
chmod +x "$FAKE_BIN/fzf" "$FAKE_BIN/tmux" "$HOME/.kimi-code/bin/kimi"

pick_and_run() {
    rm -f "$TEST_TMP/dispatch-args" "$TEST_TMP/tmux-args"
    TMUX=test-session PICK_PATTERN="$1" "$ROOT/files/resume" >/dev/null 2>"$TEST_TMP/run-stderr"
}

# Set up fixtures for OpenCodex (sidecar, unmapped <provider>/<model>, bare Claude),
# Hermes SQLite, Kimi private-bin, Muse JSONL, and OpenCode SQLite.
ocxid="aaaaaaaa-bbbb-cccc-dddd-111111111111"
ocxactiveid="aaaaaaaa-bbbb-cccc-dddd-333333333333"
ocxbareid="aaaaaaaa-bbbb-cccc-dddd-444444444444"
mkdir -p "$HOME/p" "$HOME/.claude/projects/-home-p" "$HOME/.config/opencodex" "$HOME/.config/providers"
printf '{"providers":{"codex":{},"commandcode":{}}}\n' > "$HOME/.config/providers/registry.json"
printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"Sidecar ocx"}}\n{"type":"assistant","message":{"role":"assistant","model":"routed-model","content":[{"type":"text","text":"ok"}]}}\n' \
    "$HOME/p" > "$HOME/.claude/projects/-home-p/$ocxid.jsonl"
printf '%s\tcommandcode\n' "$ocxid" > "$HOME/.config/opencodex/sessions.tsv"
printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"Active ocx"}}\n{"type":"assistant","message":{"role":"assistant","model":"commandcode/deepseek-v4-flash-0731","content":[{"type":"text","text":"ok"}]}}\n' \
    "$HOME/p" > "$HOME/.claude/projects/-home-p/$ocxactiveid.jsonl"
printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"Bare model"}}\n{"type":"assistant","message":{"role":"assistant","model":"gpt-5.6-sol","content":[{"type":"text","text":"ok"}]}}\n' \
    "$HOME/p" > "$HOME/.claude/projects/-home-p/$ocxbareid.jsonl"
touch -t 202407061400.00 "$HOME/.claude/projects/-home-p/"*.jsonl

mkdir -p "$HOME/.hermes" "$HOME/hermes-proj" "$HOME/.local/share/opencode" "$HOME/opencode-proj"
python3 - "$HOME/.hermes/state.db" "$HOME/hermes-proj" "$HOME/.local/share/opencode/opencode.db" "$HOME/opencode-proj" <<'PYEOF'
import json, sqlite3, sys

hdb, hcwd, ocdb, occwd = sys.argv[1:5]
conn = sqlite3.connect(hdb)
conn.executescript("""
CREATE TABLE sessions (id TEXT PRIMARY KEY, source TEXT NOT NULL, parent_session_id TEXT,
    cwd TEXT, title TEXT, started_at REAL NOT NULL, ended_at REAL, archived INTEGER NOT NULL DEFAULT 0);
CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, role TEXT NOT NULL,
    content TEXT, timestamp REAL NOT NULL);
""")
conn.execute("INSERT INTO sessions VALUES ('20240706_120000_hermes', 'cli', NULL, ?, 'Resume Hermes', 1720267200, NULL, 0)", (hcwd,))
conn.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES ('20240706_120000_hermes', 'user', 'First', 1720267200)")
conn.execute("INSERT INTO sessions VALUES ('20240706_130000_tool', 'tool', NULL, NULL, 'Hidden tool session', 1720270800, NULL, 0)")
conn.execute("INSERT INTO messages(session_id, role, content, timestamp) VALUES ('20240706_130000_tool', 'user', 'Hidden', 1720270800)")
conn.commit(); conn.close()

headless = json.dumps([{"permission": n, "pattern": "*", "action": "deny"} for n in ("question", "plan_enter", "plan_exit")])
partial = json.dumps([{"permission": "plan_enter", "pattern": "*", "action": "deny"}])
conn = sqlite3.connect(ocdb)
conn.execute("CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, permission TEXT, time_updated INTEGER NOT NULL)")
for i in range(150):
    conn.execute("INSERT INTO session VALUES (?, NULL, ?, 'programmatic-run', ?, ?)", (f"ses_headless{i:03d}", occwd, headless, 1720440000000 + i))
conn.execute("INSERT INTO session VALUES ('ses_interactive', NULL, ?, 'Resume OpenCode', NULL, 1720353600000)", (occwd,))
conn.execute("INSERT INTO session VALUES ('ses_partialdeny', NULL, ?, 'Config-restricted session', ?, 1720353500000)", (occwd, partial))
conn.execute("INSERT INTO session VALUES ('ses_child', 'ses_interactive', ?, 'Subagent session', NULL, 1720353700000)", (occwd,))
conn.commit(); conn.close()
PYEOF

kmid="session_8a0c1def-382d-4693-bba9-68cccb63753d"
kmcwd="$HOME/kimi-proj"
kmdir="$HOME/.kimi-code/sessions/wd_kimi/$kmid"
mkdir -p "$kmcwd" "$kmdir" "$HOME/.kimi-code/sessions/wd_empty/session_empty"
printf '{"createdAt":"2024-07-08T12:00:00.000Z","updatedAt":"2024-07-08T12:30:00.000Z","title":"Resume Kimi","isCustomTitle":false}\n' > "$kmdir/state.json"
printf '{"createdAt":"2024-07-08T13:00:00.000Z","updatedAt":"2024-07-08T13:00:00.000Z","title":"","isCustomTitle":false}\n' > "$HOME/.kimi-code/sessions/wd_empty/session_empty/state.json"
printf '{"sessionId":"%s","sessionDir":"%s","workDir":"%s"}\n' "$kmid" "$kmdir" "$kmcwd" > "$HOME/.kimi-code/session_index.jsonl"

msid="7e6d5c4b-3a29-4180-9f7e-6d5c4b3a2918"
mscwd="$HOME/muse-proj"
msdir="$XDG_DATA_HOME/muse/sessions/2024/07/09/$msid"
msempty="$XDG_DATA_HOME/muse/sessions/2024/07/09/00000000-0000-4000-8000-000000000000"
mkdir -p "$mscwd" "$msdir" "$msempty"
{
    printf '{"payload_type":"runtime.session.metadata","payload":{"kind":"metadata","record":{"workspace_root":"%s"}}}\n' "$mscwd"
    printf '{"payload_type":"runtime.session","payload":{"kind":"run","event":{"kind":"started","prompt":"Resume Muse work"}}}\n'
    printf '{"payload_type":"runtime.session","payload":{"kind":"run","event":{"kind":"started","prompt":"Later turn ignored"}}}\n'
} > "$msdir/session.jsonl"
printf '{"payload_type":"runtime.session.metadata","payload":{"kind":"metadata","record":{"workspace_root":"%s"}}}\n' "$HOME/muse-empty" > "$msempty/session.jsonl"
touch -t 202407091200.00 "$msdir/session.jsonl" "$msempty/session.jsonl"

# 1. Codex dispatch survives tmux rename failure; also verify cross-harness filtering on the full listing.
pick_and_run "cx|test-session|"
[[ "$(cat "$TEST_TMP/tmux-args")" == $'rename-window\n--\ncodex' ]] || fail "unexpected tmux args"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\nresume\ntest-session' "$FAKE_BIN/codex")" ]] \
    || fail "codex did not dispatch after tmux failure"

listing=$(cat "$TEST_TMP/listing")
[[ "$listing" != *"Hidden tool session"* ]] || fail "Hermes tool session leaked"
[[ "$listing" != *"session_empty"* ]] || fail "untitled Kimi session leaked"
[[ "$listing" != *"00000000-0000-4000-8000-000000000000"* && "$listing" != *"Later turn ignored"* ]] \
    || fail "unprompted Muse session or later turn leaked"
[[ "$listing" != *"programmatic-run"* && "$listing" != *"Subagent session"* && "$listing" == *"Config-restricted session"* ]] \
    || fail "OpenCode headless/child/partial-deny filtering broken"
grep -F "$ocxbareid" "$TEST_TMP/listing" | grep -Fq "cc|$ocxbareid" \
    && ! grep -F "$ocxbareid" "$TEST_TMP/listing" | grep -Fq "ocx|" \
    || fail "bare unmapped Claude model was misrouted to OpenCodex"

# 2. OpenCodex sidecar + unmapped <provider>/<model> recovery.
pick_and_run "ocx|$ocxid|"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\nrun\ncommandcode\nclaude\n--resume\n%s' "$FAKE_BIN/opencodex" "$ocxid")" ]] \
    || fail "sidecar OpenCodex dispatch failed"
pick_and_run "ocx|$ocxactiveid|"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\nrun\ncommandcode\nclaude\n--resume\n%s' "$FAKE_BIN/opencodex" "$ocxactiveid")" ]] \
    || fail "unmapped OpenCodex provider recovery failed"

# 3. Hermes, private-bin Kimi, Muse (in workspace), and OpenCode dispatch.
pick_and_run "hm|20240706_120000_hermes|"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\nchat\n--resume\n20240706_120000_hermes' "$FAKE_BIN/hermes")" ]] \
    || fail "Hermes dispatch failed"

PATH="$FAKE_BIN:/usr/bin:/bin" pick_and_run "km|$kmid|"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\n--session\n%s' "$HOME/.kimi-code/bin/kimi" "$kmid")" ]] \
    || fail "private Kimi dispatch failed"

pick_and_run "ms|$msid|"
[[ "$(cat "$TEST_TMP/dispatch-args")" == "$(printf '%s\n%s\nresume\n%s' "$mscwd" "$FAKE_BIN/muse" "$msid")" ]] \
    || fail "Muse workspace dispatch failed"

pick_and_run "oc|ses_interactive|"
[[ "$(tail -n +2 "$TEST_TMP/dispatch-args")" == "$(printf '%s\n--session\nses_interactive' "$FAKE_BIN/opencode")" ]] \
    || fail "OpenCode dispatch failed"

echo "resume format tests passed"
