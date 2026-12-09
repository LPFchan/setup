#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TEST_TMP=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$TEST_TMP"' EXIT

export HOME="$TEST_TMP/home"
export TEST_TMP
while IFS='=' read -r name _; do
    case "$name" in ANTHROPIC_*|CLAUDE_CODE_EFFORT_LEVEL) unset "$name" ;; esac
done < <(env)
export PROVIDERS_REGISTRY="$HOME/.config/providers/registry.json"
export PROVIDER_STATE_PATH="$HOME/.config/providers/state.json"
export CODEX_HOME="$TEST_TMP/codex \"home"
export OPENCODEX_PICKER_STATE="$HOME/.config/opencodex/picker-state.json"
export PROVIDERS_CAPABILITIES_PATH="$TEST_TMP/capabilities.json"
mkdir -p "$HOME/.opencodex" "$(dirname "$PROVIDERS_REGISTRY")" "$CODEX_HOME" "$TEST_TMP/proxy/v1" "$HOME/.kimi-code/bin"
jq '.providers.commandcode.enabled = true | .providers.openrouter.enabled = true | .providers.kimicode.enabled = true' \
    "$ROOT/files/provider-registry.json" > "$PROVIDERS_REGISTRY"

printf '{"data":[]}' > "$TEST_TMP/proxy/v1/models"
proxy_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server --bind 127.0.0.1 --directory "$TEST_TMP/proxy" "$proxy_port" >/dev/null 2>&1 &
proxy_pid=$!
trap 'kill "$proxy_pid" 2>/dev/null; rm -rf "$TEST_TMP"' EXIT
proxy_up() { printf '{"port":%s}' "$proxy_port" > "$HOME/.opencodex/runtime-port.json"; }
proxy_down() { printf '{"port":9}' > "$HOME/.opencodex/runtime-port.json"; }
proxy_up
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$proxy_port/v1/models" >/dev/null && break; sleep 0.1; done

cc_model="xiaomi/mimo-v2.5-pro"
cc_opus="moonshotai/Kimi-K3"
expected_model="commandcode/$cc_model"
python3 - "$CODEX_HOME/opencodex-catalog.json" "$cc_model" "$cc_opus" MiniMaxAI/MiniMax-M3 <<'PY'
import json, sys
models = sorted(set(sys.argv[2:]))
catalog = {"models": [
    {"slug": f"commandcode/{m.replace('-', '--').replace('/', '_')}",
     "default_reasoning_level": "medium",
     "supported_reasoning_levels": [{"effort": e} for e in ("low", "medium", "high")]}
    for m in models
]}
json.dump(catalog, open(sys.argv[1], "w"))
PY

fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$TEST_TMP/ocx" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    account)
        printf 'account %s\n' "${3:-}" >> "$TEST_TMP/ocx-calls"
        printf '{"accounts":[{"type":"oauth","needsReauth":false}]}\n'
        ;;
    claude)
        printf '%s\n' "$@" > "$TEST_TMP/claude-args"
        env | grep -E '^(ANTHROPIC_|CLAUDE_CODE_EFFORT_LEVEL=)' | sort > "$TEST_TMP/claude-env"
        sid=""; previous=""
        for arg in "$@"; do
            case "$previous" in --session-id|--resume|-r) sid="$arg" ;; esac
            previous="$arg"
        done
        if [[ -n "${EXPECT_PRECLAIM:-}" && -n "$sid" ]]; then
            grep -Fqx "$sid"$'\tcommandcode' "$HOME/.config/opencodex/sessions.tsv" \
                && touch "$TEST_TMP/session-preclaimed"
        fi
        if [[ -n "$sid" ]]; then
            jsonl="$HOME/.claude/projects/-test-proj/$sid.jsonl"
            mkdir -p "$(dirname "$jsonl")"
            printf '{"type":"user","message":{"role":"user","content":"turn"}}\n' >> "$jsonl"
        fi
        ;;
    *) printf '%s\n' "$@" > "$TEST_TMP/ocx-args" ;;
esac
EOF
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$TEST_TMP/codex-args"\n' > "$TEST_TMP/codex"
printf '#!/usr/bin/env bash\nexit 0\n' > "$TEST_TMP/claude"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$TEST_TMP/kimi-args"\n' > "$HOME/.kimi-code/bin/kimi"
chmod +x "$TEST_TMP/ocx" "$TEST_TMP/claude" "$TEST_TMP/codex" "$HOME/.kimi-code/bin/kimi"
printf '{"version":1,"providers":{}}\n' > "$PROVIDERS_CAPABILITIES_PATH"
export PATH="$TEST_TMP:/usr/bin:/bin"

# 1. Codex launch: catalog quoting with spaces/quotes in CODEX_HOME, arg forwarding,
#    and post-harness --model stays untouched.
expected_catalog_override=$(python3 -c 'import json,sys; print("model_catalog_json=" + json.dumps(sys.argv[1], ensure_ascii=False))' "$CODEX_HOME/opencodex-catalog.json")
"$ROOT/files/opencodex" run commandcode --model "$cc_model" codex --sandbox read-only --model kept
[[ $(cat "$TEST_TMP/codex-args") == "$(printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
    -c "$expected_catalog_override" -m "$expected_model" --sandbox read-only --model kept)" ]] \
    || fail "Codex did not receive catalog override, routed model, and forwarded args"

# 2. Native capability effort forwarded unchanged; unsupported effort and missing --model rejected.
cat > "$PROVIDERS_CAPABILITIES_PATH" <<'EOF'
{"version":1,"providers":{"commandcode":{"models":{"xiaomi/mimo-v2.5-pro":{"reasoning":{"support":"full","supported_efforts":["native-balanced"]}}}}}}
EOF
"$ROOT/files/opencodex" run commandcode --effort native-balanced --model "$cc_model" codex
grep -Fqx 'model_reasoning_effort="native-balanced"' "$TEST_TMP/codex-args" \
    || fail "native provider effort was not forwarded to Codex"
! "$ROOT/files/opencodex" run commandcode --effort native-unsupported --model "$cc_model" codex 2>/dev/null \
    || fail "unsupported native effort was accepted"
printf '{"version":1,"providers":{}}\n' > "$PROVIDERS_CAPABILITIES_PATH"
! "$ROOT/files/opencodex" run commandcode codex 2>/dev/null \
    || fail "non-resume launch without --model was accepted"

# 3. Locally disabled provider is rejected by run and hidden from list --json;
#    list --json runs without TTY or invoking ocx and reports proxy state.
mkdir -p "$(dirname "$PROVIDER_STATE_PATH")"
printf '{"version":1,"providers":{"commandcode":{"enabled":false}}}\n' > "$PROVIDER_STATE_PATH"
! "$ROOT/files/opencodex" run commandcode --model "$cc_model" codex 2>/dev/null \
    || fail "disabled provider was accepted by run"
"$ROOT/files/opencodex" list --json </dev/null \
    | jq -e '[.providers[].name] | index("commandcode") == null' >/dev/null \
    || fail "list --json surfaced locally disabled provider"
rm "$PROVIDER_STATE_PATH"

proxy_down
ocx_calls_before=$(wc -l < "$TEST_TMP/ocx-calls" 2>/dev/null || echo 0)
"$ROOT/files/opencodex" list --json </dev/null > "$TEST_TMP/list-json"
[[ $(wc -l < "$TEST_TMP/ocx-calls" 2>/dev/null || echo 0) -eq $ocx_calls_before ]] \
    || fail "list invoked ocx"
jq -e --arg model "$expected_model" '
    .proxy == {"running": false, "port": null}
    and ([.providers[] | select(.name == "commandcode") | .models[] | select(.id == $model) | .efforts]
         | first == ["low","medium","high","default"])
' "$TEST_TMP/list-json" >/dev/null || fail "list --json shape mismatch"

# 4. Proxy / ocx boundary: stopped proxy refuses launch; running proxy launches
#    codex without ocx on PATH; claude requires ocx; ocx discovered in nvm bin.
! "$ROOT/files/opencodex" run commandcode --model "$cc_model" codex 2>/dev/null \
    || fail "run launched with proxy down"
proxy_up
mv "$TEST_TMP/ocx" "$TEST_TMP/ocx.off"
rm -f "$TEST_TMP/codex-args"
"$ROOT/files/opencodex" run commandcode --model "$cc_model" codex \
    || fail "codex failed with running proxy and no ocx on PATH"
[[ -s "$TEST_TMP/codex-args" ]] || fail "codex was not launched"
! "$ROOT/files/opencodex" run commandcode --model "$cc_model" claude 2>/dev/null \
    || fail "claude launched with no ocx"
mkdir -p "$HOME/.nvm/versions/node/v22.0.0/bin"
mv "$TEST_TMP/ocx.off" "$HOME/.nvm/versions/node/v22.0.0/bin/ocx"
"$ROOT/files/opencodex" --nvm-probe || fail "launcher did not find ocx in nvm bin"
grep -qx -- '--nvm-probe' "$TEST_TMP/ocx-args" || fail "passed-through arg did not reach nvm ocx"
mv "$HOME/.nvm/versions/node/v22.0.0/bin/ocx" "$TEST_TMP/ocx"

# 5. Private Kimi bin discovery and unsupported explicit effort rejection.
"$ROOT/files/opencodex" run commandcode --model "$cc_model" kimi
[[ $(cat "$TEST_TMP/kimi-args") == "$(printf '%s\n%s' -m "$expected_model")" ]] \
    || fail "private Kimi did not receive routed model"
! "$ROOT/files/opencodex" run commandcode --effort low --model "$cc_model" kimi 2>/dev/null \
    || fail "kimi accepted explicit effort it cannot transmit"

# 6. Claude launch env/flags, session sidecar preclaim/dedup, and non-claude exclusion.
"$ROOT/files/opencodex" run commandcode --effort default --model "$cc_model" claude
[[ $(awk 'previous == "--model" { print; exit } { previous = $0 }' "$TEST_TMP/claude-args") == "$expected_model" ]] \
    || fail "claude was not launched with --model <routed model>"
! grep -q '^CLAUDE_CODE_EFFORT_LEVEL=' "$TEST_TMP/claude-env" \
    || fail "'default' effort set CLAUDE_CODE_EFFORT_LEVEL"
! grep -q '^ANTHROPIC_DEFAULT_' "$TEST_TMP/claude-env" \
    || fail "launch set legacy ANTHROPIC_DEFAULT_* env vars"

EXPECT_PRECLAIM=1 "$ROOT/files/opencodex" run commandcode --effort max --model "$cc_model" claude
grep -Fqx 'CLAUDE_CODE_EFFORT_LEVEL=max' "$TEST_TMP/claude-env" \
    || fail "explicit effort did not propagate CLAUDE_CODE_EFFORT_LEVEL"
generated_id=$(awk 'previous == "--session-id" { print; exit } { previous = $0 }' "$TEST_TMP/claude-args")
[[ -n "$generated_id" && -e "$TEST_TMP/session-preclaimed" ]] \
    || fail "new Claude session was not preclaimed before child launch"

resume_id="11111111-2222-4333-8444-555555555555"
"$ROOT/files/opencodex" run commandcode --model "$cc_model" claude --resume "$resume_id"
! grep -Fqx -- '--session-id' "$TEST_TMP/claude-args" \
    || fail "--resume was combined with a generated --session-id"
"$ROOT/files/opencodex" run commandcode --model "$cc_model" claude --resume "$resume_id"
[[ $(grep -c "^$resume_id"$'\t' "$HOME/.config/opencodex/sessions.tsv") == 1 ]] \
    || fail "resume duplicated session sidecar entry"

short_resume_id="aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
"$ROOT/files/opencodex" run commandcode --model "$cc_model" claude -r "$short_resume_id"
! grep -Fqx -- '--session-id' "$TEST_TMP/claude-args" \
    || fail "short -r resume was combined with a generated --session-id"
grep -Fqx "$short_resume_id"$'\tcommandcode' "$HOME/.config/opencodex/sessions.tsv" \
    || fail "short -r resume did not record session sidecar entry"
(( $(wc -l < "$HOME/.config/opencodex/sessions.tsv") == 4 )) \
    || fail "non-claude launches leaked into sessions.tsv"

# 7. Resume recovers model from transcript (skipping <synthetic> and torn line),
#    explicit --model overrides it, and foreign provider transcripts are rejected.
transcript_dir="$HOME/.claude/projects/-test-proj"
transcript_id="66666666-7777-4888-8999-aaaaaaaaaaaa"
session_model="commandcode/MiniMaxAI/MiniMax-M3"
{
    printf '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' "$session_model"
    printf '{"type":"assistant","message":{"role":"assistant","model":"<synthetic>"}}\n'
    printf '{"type":"assistant","message":{"role":"assist\n'
} > "$transcript_dir/$transcript_id.jsonl"
"$ROOT/files/opencodex" run commandcode claude --resume "$transcript_id"
grep -Fqx "ANTHROPIC_MODEL=$session_model" "$TEST_TMP/claude-env" \
    || fail "resume did not recover session model from transcript"
"$ROOT/files/opencodex" run commandcode --model "$cc_opus" claude --resume "$transcript_id"
grep -Fqx "ANTHROPIC_MODEL=commandcode/$cc_opus" "$TEST_TMP/claude-env" \
    || fail "explicit --model did not override transcript model"

foreign_id="77777777-8888-4999-8aaa-bbbbbbbbbbbb"
printf '{"type":"assistant","message":{"role":"assistant","model":"openrouter/deepseek-v4-flash-0731"}}\n' \
    > "$transcript_dir/$foreign_id.jsonl"
! "$ROOT/files/opencodex" run commandcode claude --resume "$foreign_id" 2>/dev/null \
    || fail "foreign provider transcript model was not rejected"

# 8. Core Python unit guards: provider state, capability snapshot isolation,
#    OAuth login/sync, picker state persistence/recovery, arg/slug parsers.
python3 - "$ROOT/files/opencodex" "$PROVIDERS_REGISTRY" <<'PY'
import copy, json, runpy, sys, tempfile, types
from pathlib import Path

namespace = runpy.run_path(sys.argv[1], run_name="opencodex_test")
registry = json.loads(Path(sys.argv[2]).read_text())
module_globals = namespace["choose_launch"].__globals__

# Provider state overrides OpenAI-compatible providers; OAuth remains registry-owned; malformed raises.
provider_state_path = Path(tempfile.mkdtemp()) / "state.json"
module_globals["PROVIDER_STATE"] = provider_state_path
assert "commandcode" in namespace["enabled_providers"](registry)
provider_state_path.write_text(json.dumps({
    "version": 1,
    "providers": {"commandcode": {"enabled": False}, "codex": {"enabled": False}, "anthropic": {"enabled": False}},
}))
disabled = namespace["enabled_providers"](registry)
assert "commandcode" not in disabled and "codex" in disabled and "anthropic" in disabled
assert namespace["provider_model_options"]("other", registry, {"commandcode/hidden": {"id": "commandcode/hidden", "efforts": []}}) == []

registry_disabled = copy.deepcopy(registry)
registry_disabled["providers"]["commandcode"]["enabled"] = False
provider_state_path.write_text(json.dumps({"version": 1, "providers": {"commandcode": {"enabled": True}}}))
assert "commandcode" in namespace["enabled_providers"](registry_disabled)

provider_state_path.write_text(json.dumps({"version": 99, "providers": {}}))
try:
    namespace["enabled_providers"](registry)
except namespace["UserError"]:
    pass
else:
    raise AssertionError("malformed provider state was accepted")
provider_state_path.unlink()

# Capability snapshot never probes network, overrides catalog efforts, and keeps malformed files untouched.
capability_path = provider_state_path.parent / "capabilities.json"
capability_payload = {
    "version": 1,
    "providers": {
        "openrouter": {"provider": "openrouter", "models": {
            "openai/gpt-5": {"provider": "openrouter", "id": "openai/gpt-5",
                             "reasoning": {"support": "full", "supported_efforts": ["low", "medium", "high"]}},
        }},
        "commandcode": {"provider": "commandcode", "models": {
            "xiaomi/mimo-v2.5-pro": {"provider": "commandcode", "id": "xiaomi/mimo-v2.5-pro",
                                     "reasoning": {"support": "none", "supported_efforts": []}},
        }},
    },
}
capability_path.write_text(json.dumps(capability_payload))
module_globals["PROVIDER_CAPABILITIES"] = capability_path
orig_urlopen, orig_live = namespace["urllib"].request.urlopen, module_globals["live_model_index"]
try:
    namespace["urllib"].request.urlopen = lambda *a, **kw: (_ for _ in ()).throw(AssertionError("network probed"))
    module_globals["live_model_index"] = lambda: {}
    merged = namespace["merged_model_index"](registry)
    assert namespace["model_efforts"](merged["commandcode/xiaomi/mimo-v2.5-pro"]) == ["default"]
    assert namespace["model_efforts"](merged["openrouter/openai/gpt-5"]) == ["low", "medium", "high", "default"]
finally:
    namespace["urllib"].request.urlopen, module_globals["live_model_index"] = orig_urlopen, orig_live

capability_path.write_text("{truncated")
assert namespace["provider_capability_view"]() == {}
assert capability_path.read_text() == "{truncated"
capability_path.write_text(json.dumps(capability_payload))

# OAuth: fresh login syncs once, healthy account does neither, failed sync raises.
orig_run = namespace["subprocess"].run
calls = []
try:
    def fresh_run(cmd, **kw):
        calls.append(cmd[1:])
        return types.SimpleNamespace(returncode=0, stdout='{"accounts":[]}' if cmd[1:3] == ["account", "list"] else "", stderr="")
    namespace["subprocess"].run = fresh_run
    assert namespace["ensure_provider_auth"]("anthropic") is True
    assert calls == [["account", "list", "anthropic", "--json", "--all"], ["login", "anthropic"], ["sync"]]

    calls.clear()
    namespace["subprocess"].run = lambda cmd, **kw: (calls.append(cmd[1:]) or types.SimpleNamespace(
        returncode=0, stdout='{"accounts":[{"type":"oauth","needsReauth":false}]}', stderr=""))
    assert namespace["ensure_provider_auth"]("anthropic") is False
    assert calls == [["account", "list", "anthropic", "--json", "--all"]]

    namespace["subprocess"].run = lambda cmd, **kw: types.SimpleNamespace(
        returncode=1 if cmd[1:] == ["sync"] else 0,
        stdout='{"accounts":[]}' if cmd[1:3] == ["account", "list"] else "", stderr="")
    try:
        namespace["ensure_provider_auth"]("anthropic")
    except namespace["UserError"]:
        pass
    else:
        raise AssertionError("failed post-login sync was ignored")
finally:
    namespace["subprocess"].run = orig_run

# Model grouping, stale state recovery, disk state round-trip/migration/corruption, and late index swap.
index = {
    "gpt-5.6-sol": {"id": "gpt-5.6-sol", "efforts": ["low", "medium", "high"]},
    "commandcode/xiaomi/mimo-v2.5-pro": {"id": "commandcode/xiaomi/mimo-v2.5-pro", "efforts": ["low", "medium", "high"]},
    "unknown/mystery": {"id": "unknown/mystery", "efforts": []},
}
providers = namespace["enabled_providers"](registry)
assert namespace["provider_model_options"]("commandcode", registry, index)[0][:2] == ("xiaomi/mimo-v2.5-pro", "commandcode/xiaomi/mimo-v2.5-pro")
assert [m for _, m, _ in namespace["provider_model_options"]("codex", registry, index)] == ["gpt-5.6-sol"]
assert [m for _, m, _ in namespace["provider_model_options"]("other", registry, index)] == ["unknown/mystery"]

stale = namespace["ReelState"](providers, registry, index, list(namespace["HARNESSES"]), {
    "version": 1, "provider": "rotated-out", "harness": "missing",
    "models": {providers[0]: "rotated-out/model"}, "efforts": {"gpt-5.6-sol": "impossible"},
})
assert stale.selected_provider() == providers[0] and stale.selection()[1] == namespace["HARNESSES"][0]

loading = namespace["ReelState"](providers, registry, {}, list(namespace["HARNESSES"]), {
    "version": 1, "provider": "commandcode", "harness": "grok",
    "models": {"commandcode": "commandcode/xiaomi/mimo-v2.5-pro"},
    "efforts": {"commandcode/xiaomi/mimo-v2.5-pro": "medium"},
})
loading.swap_index(index)
assert loading.selected_provider() == "commandcode" and loading.selected_model() == "commandcode/xiaomi/mimo-v2.5-pro"
assert loading.selected_effort() == "medium" and "other" in loading.provider_names

state_path = Path(tempfile.mkdtemp()) / "picker-state.json"
module_globals["PICKER_STATE"] = state_path
namespace["record_picker_state"]("commandcode", "commandcode/xiaomi/mimo-v2.5-pro", "medium", "codex")
namespace["record_picker_state"]("commandcode", "commandcode/xiaomi/mimo-v2.5-pro", None, "claude")
rt = namespace["load_picker_state"]()
assert rt["harness"] == "claude" and rt["efforts"] == {"commandcode/xiaomi/mimo-v2.5-pro": "medium"}
state_path.write_text(json.dumps({"commandcode": "commandcode/moonshotai/Kimi-K3", "bad": 7}))
assert namespace["load_picker_state"]()["models"] == {"commandcode": "commandcode/moonshotai/Kimi-K3"}
for malformed in ("not json", '{"version":99,"provider":"commandcode"}'):
    state_path.write_text(malformed)
    assert namespace["load_picker_state"]() == namespace["empty_picker_state"]()

# CLI arg splitter and catalog slug decoder.
split = namespace["split_launch_args"]
assert split(["--model", "m", "--effort", "high", "codex", "-x"]) == ("m", "high", ["codex", "-x"])
assert split(["codex", "--model", "m"]) == (None, None, ["codex", "--model", "m"])
assert split(["--effort=max", "claude"]) == (None, "max", ["claude"])
assert split([]) == (None, None, [])

restore = namespace["_restore_catalog_slug"]
assert restore("commandcode/moonshotai-Kimi-K3", {"commandcode/moonshotai/Kimi-K3"}) == "commandcode/moonshotai/Kimi-K3"
assert restore("commandcode/xiaomi_mimo--v2.5--pro", set()) == "commandcode/xiaomi/mimo-v2.5-pro"
assert restore("gpt-5.6-sol", {"gpt-5.6-sol"}) == "gpt-5.6-sol"
PY

echo "opencodex launcher tests passed"
