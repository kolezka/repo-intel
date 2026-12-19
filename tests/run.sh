#!/usr/bin/env bash
# Behaviour tests for the hook script and the repo-intel CLI.
# Real graphify/codegraph are replaced by fakes that log their arguments.
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
hook="$here/hooks/repo-intel-hook.sh"
cli="$here/bin/repo-intel"
bump="$here/scripts/bump-version.sh"
pass=0 fail=0
orig_path=$PATH

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" CLAUDE_CONFIG_DIR="$work/home/.claude" TMPDIR="$work/tmp"
mkdir -p "$HOME" "$CLAUDE_CONFIG_DIR" "$TMPDIR" "$work/fakebin"
unset REPO_INTEL_BACKEND REPO_INTEL_MODEL REPO_INTEL_TOOLS
unset CLAUDE_PLUGIN_OPTION_BACKEND CLAUDE_PLUGIN_OPTION_MODEL CLAUDE_PLUGIN_OPTION_BASE_URL CLAUDE_PLUGIN_OPTION_TOOLS OLLAMA_HOST

cat > "$work/fakebin/codegraph" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$work/codegraph.log"
[ "\$1" = prompt-hook ] && printf '<codegraph_context>fake</codegraph_context>\n'
exit 0
EOF
chmod +x "$work/fakebin/codegraph"

# Fake graphify. `extract` is configurable per test via sentinel files under
# $work (absent means the default: writes a valid empty graph, exits 0, no
# warning), so build's exit-status contract can be exercised without the real
# tool:
#   graphify.exit       exit code `extract` returns (default 0)
#   graphify.no-graph   present: `extract` does not write graphify-out/graph.json
#   graphify.bad-json   present: `extract` writes invalid JSON to graph.json
#   graphify.warn       present: its contents are printed to stderr as-is
#                        (used to simulate graphify's partial-parse warning)
cat > "$work/fakebin/graphify" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$work/graphify.log"
if [ "\$1" = prompt-hook ]; then
  printf '<codegraph_context>fake</codegraph_context>\n'
  exit 0
fi
# Like the real one, hook install marks its section of post-commit and uninstall removes it.
if [ "\$1" = hook ]; then
  hooks=\$(git rev-parse --path-format=absolute --git-path hooks) || exit 1
  case "\$2" in
    install) mkdir -p "\$hooks"; printf '#!/bin/sh\n# graphify-hook-start\ngraphify update .\n# graphify-hook-end\n' > "\$hooks/post-commit" ;;
    uninstall) rm -f "\$hooks/post-commit" ;;
  esac
  exit 0
fi
if [ "\$1" = extract ]; then
  printf '%s\n' "\${OLLAMA_HOST-}" >> "$work/ollama-host.log"
  [ -f "$work/graphify.warn" ] && /bin/cat "$work/graphify.warn" >&2
  if [ ! -f "$work/graphify.no-graph" ]; then
    mkdir -p graphify-out
    if [ -f "$work/graphify.bad-json" ]; then
      printf '{not json' > graphify-out/graph.json
    else
      printf '{}\n' > graphify-out/graph.json
    fi
  fi
  ec=0
  [ -f "$work/graphify.exit" ] && ec=\$(/bin/cat "$work/graphify.exit")
  exit "\$ec"
fi
exit 0
EOF
chmod +x "$work/fakebin/graphify"

# Fake codebase-memory-mcp. Indexed repos are kept one root path per line in
# $work/cbm.projects. Sentinels under $work:
#   cbm.list-fail       list_projects exits 1 with an error message
#   cbm.index-exit      exit code index_repository returns (default 0)
#   cbm.index-status    status index_repository reports (default "indexed")
cat > "$work/fakebin/codebase-memory-mcp" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$work/cbm.log"
[ "\$1" = --version ] && { echo 'codebase-memory-mcp 0.0.0-fake'; exit 0; }
[ "\$1" = cli ] || exit 0
shift; [ "\$1" = --quiet ] && shift
case \$1 in
list_projects)
  [ -f "$work/cbm.list-fail" ] && { echo 'admission conflict' >&2; exit 1; }
  touch "$work/cbm.projects"
  jq -Rn '{projects: [inputs | {name: ("p-" + (split("/") | last)), root_path: ., branch: "main"}]}' < "$work/cbm.projects" ;;
index_repository)
  [ "\$2" = --repo-path ] || exit 2
  st=indexed; [ -f "$work/cbm.index-status" ] && st=\$(/bin/cat "$work/cbm.index-status")
  ec=0; [ -f "$work/cbm.index-exit" ] && ec=\$(/bin/cat "$work/cbm.index-exit")
  [ "\$st" = indexed ] && [ "\$ec" = 0 ] && printf '%s\n' "\$3" >> "$work/cbm.projects"
  printf '{"project":"p","status":"%s","files_indexed":2,"nodes":3,"edges":4}\n' "\$st"
  exit "\$ec" ;;
esac
exit 0
EOF
chmod +x "$work/fakebin/codebase-memory-mcp"

# Fake qmd. Like the real one, it uses ./.qmd/ when present (collections one name per
# line in .qmd/collections, unembedded count in .qmd/pending), else a global index.
# Sentinels under $work:
#   qmd.embed-fail      embed exits 1
#   qmd.embed-noop      embed exits 0 but leaves documents without vectors
#   qmd.foreign         status reports a different index
cat > "$work/fakebin/qmd" <<EOF
#!/bin/sh
printf '%s|%s\n' "\$(pwd -P)" "\$*" >> "$work/qmd.log"
docs() { find . -name '*.md' -not -path './.git/*' -not -path './.qmd/*' | wc -l | tr -d ' '; }
case \$1 in
--version) echo 'qmd 0.0.0-fake' ;;
init) mkdir -p .qmd && echo 'collections: {}' > .qmd/index.yml && : > .qmd/collections && echo 'ready to go with new local index' ;;
collection)
  case \$2 in
  list) if [ -s .qmd/collections ]; then echo 'Collections (1):'; else echo "No collections found. Run 'qmd collection add .' to create one."; fi ;;
  add) [ "\$3" = . ] && [ "\$4" = --name ] || exit 2
       grep -qx "\$5" .qmd/collections 2>/dev/null && { echo "Collection '\$5' already exists."; exit 1; }
       echo "\$5" >> .qmd/collections; docs > .qmd/pending ;;
  esac ;;
status)
  if [ -f "$work/qmd.foreign" ] || [ ! -d .qmd ]; then echo "Index: $work/global/index.sqlite"; else echo "Index: \$(pwd -P)/.qmd/index.sqlite"; fi
  echo; echo 'Documents'; echo "  Total:    \$(docs) files indexed"
  p=\$(/bin/cat .qmd/pending 2>/dev/null || echo 0); [ "\$p" = 0 ] || echo "  Pending:  \$p need embedding (run 'qmd embed')" ;;
update) docs > .qmd/pending; echo '✓ All collections updated.' ;;
embed)
  [ -f "$work/qmd.embed-fail" ] && { echo 'model download failed' >&2; exit 1; }
  [ -f "$work/qmd.embed-noop" ] || echo 0 > .qmd/pending ;;
esac
exit 0
EOF
chmod +x "$work/fakebin/qmd"
export PATH="$work/fakebin:$PATH"

# Fake installers, one per own directory so a test can compose an install-time
# PATH from exactly the tools it wants "present", never falling through to the
# real uv/pipx/pnpm/npm on this machine. Each logs its argv and honours a
# "<name>.fail" sentinel to simulate a failing install.
for tool in uv pipx pnpm npm; do
  mkdir -p "$work/bin-$tool"
  /bin/cat > "$work/bin-$tool/$tool" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$work/$tool.log"
[ -f "$work/$tool.fail" ] && exit 1
exit 0
EOF
  chmod +x "$work/bin-$tool/$tool"
done
# pipx also answers `list --short`, driven by "$work/pipx.list" (absent or no
# matching line means pipx does not manage that package).
/bin/cat > "$work/bin-pipx/pipx" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$work/pipx.log"
[ -f "$work/pipx.fail" ] && exit 1
if [ "\$1" = list ] && [ "\$2" = --short ]; then
  [ -f "$work/pipx.list" ] && /bin/cat "$work/pipx.list"
fi
exit 0
EOF
chmod +x "$work/bin-pipx/pipx"
mkdir -p "$work/bin-claude"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/claude.log"\n' "$work" > "$work/bin-claude/claude"; chmod +x "$work/bin-claude/claude"
# setup runs install, so every test that runs setup on the default PATH needs these.
export PATH="$work/bin-uv:$work/bin-pnpm:$work/bin-claude:$PATH"
install_path() { # space-separated dirs under $work to expose, e.g. "bin-uv fakebin"
  local p="/usr/bin:/bin" d
  for d in "$@"; do p="$work/$d:$p"; done
  printf '%s' "$p"
}

ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
ko() { fail=$((fail + 1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; }
check() { # name, status (0 = pass), detail shown on failure
  if [ "$2" = 0 ]; then ok "$1"; else ko "$1" "$3"; fi
}

new_repo() {
  local d="$work/repos/$1"
  mkdir -p "$d" && git -C "$d" init -q && git -C "$d" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  printf '%s' "$d"
}

profile_options() { # plugin options as JSON
  jq -n --argjson options "$1" '{pluginConfigs: {"repo-intel@kolezka": {options: $options}}}' > "$CLAUDE_CONFIG_DIR/settings.json"
}

hook_json() { # cwd, extra fields as JSON
  jq -cn --arg cwd "$1" --argjson extra "${2:-{\}}" '{session_id: "s1", cwd: $cwd} + $extra'
}

run_hook() { # event, json
  printf '%s' "$2" | sh "$hook" "$1"
}

# An empty hook response means allow. jq -e alone can exit successfully on empty stdin.
hook_assert() { jq -ne --argjson response "$out" "\$response | $1" >/dev/null 2>&1; }

echo "hook"

hooks_json="$here/hooks/hooks.json"
jq -e '(.hooks | keys) == ["PreToolUse", "SessionStart"] and (.hooks.PreToolUse | length) == 1
  and .hooks.PreToolUse[0].matcher == "Skill|Agent|Task"
  and .hooks.PreToolUse[0].hooks == [{"type": "command", "command": "sh \"${CLAUDE_PLUGIN_ROOT}/hooks/repo-intel-hook.sh\" pre-llm", "timeout": 3}]' "$hooks_json" >/dev/null
check "hooks.json keeps the build guard as is and adds only the SessionStart link hook (no per-prompt or per-search hooks)" $? "got: $(jq -c . "$hooks_json")"

both=$(new_repo both); mkdir -p "$both/.codegraph" "$both/graphify-out"; echo '{}' > "$both/graphify-out/graph.json"
for ev in session-start prompt pre-search; do
  out=$(run_hook "$ev" "$(hook_json "$both" '{"tool_name":"Bash","tool_input":{"command":"rg -n foo"},"prompt":"who calls parseConfig?"}')")
  check "hook prints nothing for the retired $ev event" "$([ -z "$out" ]; echo $?)" "got: $out"
done
skill_full=$(hook_json "$both" '{"tool_name":"Skill","tool_input":{"skill":"graphify","args":"."}}')
out=$(run_hook pre-llm "$skill_full")
check "pre-llm allows everything when no backend is set" "$([ -z "$out" ]; echo $?)" "got: $out"

export CLAUDE_PLUGIN_OPTION_BACKEND=litellm CLAUDE_PLUGIN_OPTION_MODEL=deepseek-v4-flash
out=$(run_hook pre-llm "$skill_full")
hook_assert '.hookSpecificOutput.permissionDecision == "deny" and (.hookSpecificOutput.permissionDecisionReason | test("litellm/deepseek-v4-flash"))'
check "pre-llm denies a /graphify build when a backend is set" $? "got: $out"

out=$(run_hook pre-llm "$(hook_json "$both" '{"tool_name":"Skill","tool_input":{"skill":"graphify","args":"query \"who owns auth\""}}')")
check "pre-llm allows /graphify query" "$([ -z "$out" ]; echo $?)" "got: $out"

out=$(run_hook pre-llm "$(hook_json "$both" '{"tool_name":"Agent","tool_input":{"prompt":"You are a graphify extraction subagent. Read the files"}}')")
hook_assert '.hookSpecificOutput.permissionDecision == "deny"'
check "pre-llm denies extraction subagents" $? "got: $out"

out=$(run_hook pre-llm "$(hook_json "$both" '{"tool_name":"Agent","tool_input":{"prompt":"review this diff"}}')")
check "pre-llm leaves other subagents alone" "$([ -z "$out" ]; echo $?)" "got: $out"

out=$(REPO_INTEL_BACKEND=agent run_hook pre-llm "$skill_full")
check "REPO_INTEL_BACKEND=agent overrides the hook options" "$([ -z "$out" ]; echo $?)" "got: $out"

fresh=$(new_repo fresh)
out=$(run_hook pre-llm "$(hook_json "$fresh" '{"tool_name":"Skill","tool_input":{"skill":"graphify","args":"."}}')")
hook_assert '.hookSpecificOutput.permissionDecision == "deny"' 2>&1
check "pre-llm denies the first build in a repo with no graph yet" $? "got: $out"

mono=$(new_repo mono); mkdir -p "$mono/pkg/.codegraph"
out=$(run_hook pre-llm "$(hook_json "$mono/pkg" '{"tool_name":"Skill","tool_input":{"skill":"graphify","args":"."}}')")
hook_assert '.hookSpecificOutput.permissionDecision == "deny"' 2>&1
check "hook uses plugin options in a nested graph directory" $? "got: $out"

mkdir -p "$XDG_CONFIG_HOME/repo-intel"
printf '{"llm":{"backend":"ollama","model":"qwen3"}}' > "$XDG_CONFIG_HOME/repo-intel/config.json"
out=$(CLAUDE_PLUGIN_OPTION_MODEL= run_hook pre-llm "$(hook_json "$fresh" '{"tool_name":"Skill","tool_input":{"skill":"graphify","args":"."}}')")
hook_assert '.hookSpecificOutput.permissionDecisionReason | test("litellm") and (test("qwen3") | not)'
check "hook never mixes the option backend with the user config's model" $? "got: $out"
rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"

out=$(run_hook pre-llm "$(hook_json "$both" '{"tool_name":"Agent","tool_input":{"prompt":"Debug why the hook denies prompts saying: You are a graphify extraction subagent."}}')")
check "pre-llm only denies prompts that start as the extraction spec" "$([ -z "$out" ]; echo $?)" "got: $out"
out=$(run_hook pre-llm "$(hook_json "$both" '{"tool_name":"Task","tool_input":{"prompt":"You are a graphify extraction subagent. Read"}}')")
hook_assert '.hookSpecificOutput | .permissionDecision == "deny" and (.permissionDecisionReason | contains("/plugin configure") and contains("backend to agent"))'
check "pre-llm covers the older Task tool name and names the opt-out" $? "got: $out"
unset CLAUDE_PLUGIN_OPTION_BACKEND CLAUDE_PLUGIN_OPTION_MODEL

ms() { perl -MTime::HiRes=time -e 'printf "%.0f", time*1000'; }
payload=$(hook_json "$both" '{"tool_name":"Skill","tool_input":{"skill":"superpowers:brainstorming"}}')
start=$(ms)
for _ in 1 2 3 4 5 6 7 8 9 10; do printf '%s' "$payload" | sh "$hook" pre-llm >/dev/null; done
avg=$(( ($(ms) - start) / 10 ))
printf '       (pre-llm on an unrelated skill: %s ms avg)\n' "$avg"
check "build guard is fast on unrelated tools (<100 ms)" "$([ "$avg" -lt 100 ]; echo $?)" "avg ${avg} ms"

echo "doctor"

stale=$(new_repo stale); mkdir -p "$stale/graphify-out"; echo '{}' > "$stale/graphify-out/graph.json"
out=$(cd "$stale" && "$cli" doctor 2>&1)
check "doctor: no stale warning without a build marker" "$(! grep -q 'stale:' <<<"$out"; echo $?)" "got: $out"
git -C "$stale" rev-parse HEAD > "$stale/graphify-out/.repo-intel-built"
git -C "$stale" add -A && git -C "$stale" -c user.email=t@t -c user.name=t commit -qm "commit the graph"
out=$(cd "$stale" && "$cli" doctor 2>&1)
check "doctor: committing only the graph does not mark it stale" "$(! grep -q 'stale:' <<<"$out"; echo $?)" "got: $out"
echo 'x = 1' > "$stale/app.py"
git -C "$stale" add -A && git -C "$stale" -c user.email=t@t -c user.name=t commit -qm "code change"
out=$(cd "$stale" && "$cli" doctor 2>&1)
check "doctor: a code-only commit does not mark the graph stale" "$(! grep -q 'stale:' <<<"$out"; echo $?)" "got: $out"
echo '# decision' > "$stale/DECISIONS.md"
git -C "$stale" add -A && git -C "$stale" -c user.email=t@t -c user.name=t commit -qm "doc change"
out=$(cd "$stale" && "$cli" doctor 2>&1)
check "doctor: a doc commit after the build marks the graph stale" "$(grep -q 'stale: docs changed' <<<"$out"; echo $?)" "got: $out"

# Uncommitted work counts too: the graph is stale as soon as a doc differs from the build.
fresh=$(new_repo stale-uncommitted); mkdir -p "$fresh/graphify-out"; echo '{}' > "$fresh/graphify-out/graph.json"
echo '# guide' > "$fresh/guide.md"; echo 'x = 1' > "$fresh/app.py"
git -C "$fresh" add -A && git -C "$fresh" -c user.email=t@t -c user.name=t commit -qm base
git -C "$fresh" rev-parse HEAD > "$fresh/graphify-out/.repo-intel-built"
echo 'x = 2' > "$fresh/app.py"
out=$(cd "$fresh" && "$cli" doctor 2>&1)
check "doctor: an uncommitted code edit does not mark the graph stale" "$(! grep -q 'stale:' <<<"$out"; echo $?)" "got: $out"
echo 'changed' >> "$fresh/guide.md"
out=$(cd "$fresh" && "$cli" doctor 2>&1)
check "doctor: an unstaged doc edit marks the graph stale" "$(grep -q 'stale: docs changed' <<<"$out"; echo $?)" "got: $out"
git -C "$fresh" add guide.md
out=$(cd "$fresh" && "$cli" doctor 2>&1)
check "doctor: a staged doc edit marks the graph stale" "$(grep -q 'stale: docs changed' <<<"$out"; echo $?)" "got: $out"
git -C "$fresh" reset -q --hard
echo '# new' > "$fresh/NOTES.md"
out=$(cd "$fresh" && "$cli" doctor 2>&1)
check "doctor: a new untracked doc marks the graph stale" "$(grep -q 'stale: docs changed' <<<"$out"; echo $?)" "got: $out"

echo "claude-md"

plugin_md=$(realpath "$here/claude/CLAUDE.md")
check "the plugin ships claude/CLAUDE.md" "$([ -s "$plugin_md" ]; echo $?)" "missing $plugin_md"
gmd="$CLAUDE_CONFIG_DIR/CLAUDE.md"
stable="$CLAUDE_CONFIG_DIR/repo-intel/CLAUDE.md"
count_blocks() { grep -c '^<!-- repo-intel:global:begin' "$1"; }

rm -f "$gmd"
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md creates the global CLAUDE.md with the import" \
  "$(grep -qxF "@$stable" "$gmd" 2>/dev/null && [ "$(count_blocks "$gmd")" = 1 ]; echo $?)" "got: $(cat "$gmd" 2>/dev/null)"

printf '# Mine\nkeep me' > "$gmd"
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md keeps existing content and appends one block" \
  "$(grep -qx 'keep me' <<<"$(head -2 "$gmd")" && grep -qxF "@$stable" "$gmd" && [ "$(count_blocks "$gmd")" = 1 ]; echo $?)" "got: $(cat "$gmd")"
check "install claude-md backs up the file it changed" \
  "$(ls "$gmd".bak-repo-intel-* >/dev/null 2>&1; echo $?)" "no backup next to $gmd"

before=$(cat "$gmd"); rm -f "$gmd".bak-repo-intel-*
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md is idempotent (no change, no backup)" \
  "$([ "$(cat "$gmd")" = "$before" ] && ! ls "$gmd".bak-repo-intel-* >/dev/null 2>&1; echo $?)" "got: $(cat "$gmd")"

printf 'top\n<!-- repo-intel:global:begin -->\n@/gone/0.0.1/claude/CLAUDE.md\n<!-- repo-intel:global:end -->\nbottom\n' > "$gmd"
out=$("$cli" doctor 2>&1); rc=$?
check "doctor flags a broken import and exits nonzero" \
  "$(grep -q 'broken import' <<<"$out" && [ $rc != 0 ]; echo $?)" "rc=$rc got: $out"
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md repoints an old block in place" \
  "$(grep -qxF "@$stable" "$gmd" && ! grep -q '/gone/' "$gmd" && [ "$(head -1 "$gmd")" = top ] && [ "$(tail -1 "$gmd")" = bottom ] && [ "$(count_blocks "$gmd")" = 1 ]; echo $?)" "got: $(cat "$gmd")"
out=$("$cli" doctor 2>&1)
check "doctor reports the import as healthy after install" "$(grep -qE "claude-md +$stable" <<<"$out"; echo $?)" "got: $out"

printf 'x\n<!-- repo-intel:global:begin -->\n@/a\nno end marker\n' > "$gmd"; before=$(cat "$gmd")
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install claude-md refuses a block with no end marker and leaves the file alone" \
  "$([ $rc != 0 ] && [ "$(cat "$gmd")" = "$before" ]; echo $?)" "rc=$rc got: $(cat "$gmd")"

mkdir -p "$work/dotfiles-md"; printf 'dot\n' > "$work/dotfiles-md/CLAUDE.md"; rm -f "$gmd"; ln -s "$work/dotfiles-md/CLAUDE.md" "$gmd"
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md edits through a symlinked CLAUDE.md" \
  "$([ -L "$gmd" ] && grep -qxF "@$stable" "$work/dotfiles-md/CLAUDE.md"; echo $?)" "link: $(ls -l "$gmd")"

# Review regressions: the global writer must never lose, expose or detach user content.
ib='<!-- repo-intel:global:begin -->'; ie='<!-- repo-intel:global:end -->'
rm -f "$gmd"; printf 'a\n%s\n@/old\n%s\nmid\n%s\ndo not delete this\n' "$ib" "$ie" "$ib" > "$gmd"; before=$(cat "$gmd")
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install claude-md refuses a second unmatched begin marker and keeps the file" \
  "$([ $rc != 0 ] && [ "$(cat "$gmd")" = "$before" ]; echo $?)" "rc=$rc got: $(cat "$gmd")"
out=$("$cli" doctor 2>&1); rc=$?
check "doctor reports a malformed global block and exits nonzero" \
  "$(grep -q 'malformed' <<<"$out" && [ $rc != 0 ]; echo $?)" "rc=$rc got: $out"

printf '%s\n@%s\n' "$ib" "$plugin_md" > "$gmd"
out=$("$cli" doctor 2>&1); rc=$?
check "doctor does not call a block with no end marker healthy" \
  "$(grep -q 'malformed' <<<"$out" && [ $rc != 0 ]; echo $?)" "rc=$rc got: $out"

printf 'private\n' > "$gmd"; chmod 600 "$gmd"
"$cli" install claude-md >/dev/null 2>&1
check "install claude-md keeps the file's mode (0600 stays 0600)" \
  "$([ "$(find "$gmd" -perm 0600 | wc -l | tr -d ' ')" = 1 ]; echo $?)" "mode: $(ls -l "$gmd")"
chmod 644 "$gmd"

printf 'win\r\n%s\r\n@/old\r\n%s\r\n' "$ib" "$ie" > "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install claude-md updates a CRLF block and keeps CRLF" \
  "$([ $rc = 0 ] && grep -qF "@$stable"$'\r' "$gmd" && ! grep -q '/old' "$gmd"; echo $?)" "rc=$rc got: $(od -c "$gmd" | head -5)"
out=$("$cli" doctor 2>&1)
check "doctor reads a CRLF import as healthy" "$(grep -qE "claude-md +$stable\$" <<<"$out"; echo $?)" "got: $out"

rm -f "$gmd" "$gmd".bak-repo-intel-*; ln -s "$work/nowhere/CLAUDE.md" "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install claude-md refuses a dangling symlink and keeps the link" \
  "$([ $rc != 0 ] && [ -L "$gmd" ] && [ ! -e "$work/nowhere/CLAUDE.md" ]; echo $?)" "rc=$rc link: $(ls -l "$gmd")"

rm -f "$gmd"; printf 'one\n' > "$gmd"
"$cli" install claude-md >/dev/null 2>&1
sed -i.sedbak 's|^@.*|@/old|' "$gmd" && rm -f "$gmd.sedbak"
"$cli" install claude-md >/dev/null 2>&1
check "two installs in the same second keep two distinct backups" \
  "$([ "$(ls "$gmd".bak-repo-intel-* 2>/dev/null | wc -l | tr -d ' ')" = 2 ]; echo $?)" "backups: $(ls "$gmd".bak-repo-intel-* 2>/dev/null)"

rm -f "$gmd" "$gmd".bak-repo-intel-*; printf 'shared\n' > "$work/hard-claude.md"; ln "$work/hard-claude.md" "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install claude-md refuses a hardlinked CLAUDE.md" \
  "$([ $rc != 0 ] && [ "$(cat "$work/hard-claude.md")" = shared ]; echo $?)" "rc=$rc"
rm -f "$gmd" "$work/hard-claude.md"

alt="$work/alt-claude"
CLAUDE_CONFIG_DIR=$alt "$cli" install claude-md >/dev/null 2>&1
check "install claude-md follows CLAUDE_CONFIG_DIR" "$(grep -qxF "@$alt/repo-intel/CLAUDE.md" "$alt/CLAUDE.md" 2>/dev/null; echo $?)" "nothing in $alt"

rm -f "$gmd"
PATH=$(install_path bin-uv bin-pnpm fakebin) "$cli" install >/dev/null 2>&1
check "plain install also writes the CLAUDE.md import" "$(grep -qxF "@$stable" "$gmd" 2>/dev/null; echo $?)" "got: $(cat "$gmd" 2>/dev/null)"
rm -f "$gmd" "$work/uv.log" "$work/pnpm.log"

echo "claude-md stable link"

# The block imports a stable path that a symlink keeps pointed at the current plugin version.
cfg_reset() { rm -rf "$CLAUDE_CONFIG_DIR/repo-intel" "$gmd" "$gmd".bak-repo-intel-*; }
expect_block() { # config dir; the exact managed block install writes
  printf '%s\n%s\n@%s/repo-intel/CLAUDE.md\n%s\n' "$ib" \
    '<!-- Managed by `repo-intel install`; edits between these markers are overwritten. -->' "$1" "$ie"
}

cfg_reset
"$cli" install claude-md >/dev/null 2>&1; rc=$?
expect_block "$CLAUDE_CONFIG_DIR" > "$work/expect.md"
check "fresh config: install creates the stable link to this plugin's CLAUDE.md" \
  "$([ $rc = 0 ] && [ -L "$stable" ] && [ "$(readlink "$stable")" = "$plugin_md" ]; echo $?)" "rc=$rc link: $(ls -l "$stable" 2>&1)"
check "fresh config: CLAUDE.md is exactly the managed block importing the stable path" \
  "$(cmp -s "$work/expect.md" "$gmd"; echo $?)" "got: $(cat "$gmd" 2>/dev/null)"

before_ls=$(ls -li "$stable"); before_sum=$(cksum < "$gmd")
out=$("$cli" install claude-md 2>&1); rc=$?
check "second install is a no-op (same link, same file, no backup)" \
  "$([ $rc = 0 ] && [ -L "$stable" ] && [ "$(ls -li "$stable")" = "$before_ls" ] && [ "$(cksum < "$gmd")" = "$before_sum" ] && ! ls "$gmd".bak-repo-intel-* >/dev/null 2>&1; echo $?)" "rc=$rc out: $out"

cfg_reset
printf 'top\n%s\n<!-- old note -->\n@/cache/repo-intel/0.1.4/claude/CLAUDE.md\n%s\nbottom\n' "$ib" "$ie" > "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
{ printf 'top\n'; expect_block "$CLAUDE_CONFIG_DIR"; printf 'bottom\n'; } > "$work/expect.md"
check "an existing block with a versioned import is migrated to the stable path" \
  "$([ $rc = 0 ] && cmp -s "$work/expect.md" "$gmd" && [ "$(readlink "$stable")" = "$plugin_md" ]; echo $?)" "rc=$rc got: $(cat "$gmd")"
check "migration keeps a backup of the old file" \
  "$(grep -qF '0.1.4' "$gmd".bak-repo-intel-* 2>/dev/null; echo $?)" "backups: $(ls "$gmd".bak-repo-intel-* 2>&1)"

cfg_reset
mkdir -p "$work/plugin-old/claude" "$CLAUDE_CONFIG_DIR/repo-intel"; printf 'old\n' > "$work/plugin-old/claude/CLAUDE.md"
ln -s "$work/plugin-old/claude/CLAUDE.md" "$stable"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install repoints a link to another plugin copy" \
  "$([ $rc = 0 ] && [ "$(readlink "$stable")" = "$plugin_md" ] && [ "$(cat "$work/plugin-old/claude/CLAUDE.md")" = old ]; echo $?)" "rc=$rc link: $(ls -l "$stable")"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; ln -s "$work/gone/claude/CLAUDE.md" "$stable"
out=$("$cli" doctor 2>&1); rc=$?
check "doctor reports a dangling stable link and exits nonzero" \
  "$(grep -qE '^  claude-md-link +dangling' <<<"$out" && [ $rc != 0 ]; echo $?)" "rc=$rc got: $out"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
check "install repoints a dangling link" \
  "$([ $rc = 0 ] && [ "$(readlink "$stable")" = "$plugin_md" ]; echo $?)" "rc=$rc link: $(ls -l "$stable")"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; printf 'hand-written\n' > "$stable"; printf 'mine\n' > "$gmd"
out=$("$cli" install claude-md 2>&1); rc=$?
check "install refuses a regular file at the stable link path, nonzero exit" \
  "$([ $rc != 0 ] && grep -q 'not a symlink' <<<"$out"; echo $?)" "rc=$rc out: $out"
check "the refused install changes nothing (file, CLAUDE.md, no backup)" \
  "$([ ! -L "$stable" ] && [ "$(cat "$stable")" = hand-written ] && [ "$(cat "$gmd")" = mine ] && ! ls "$gmd".bak-repo-intel-* >/dev/null 2>&1; echo $?)" "stable: $(ls -l "$stable") gmd: $(cat "$gmd")"
out=$("$cli" doctor 2>&1); rc=$?
check "doctor reports a regular file at the stable link path and exits nonzero" \
  "$(grep -qE '^  claude-md-link +regular file' <<<"$out" && [ $rc != 0 ]; echo $?)" "rc=$rc got: $out"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; ln -s "$work/plugin-old/claude/CLAUDE.md" "$stable"
out=$("$cli" doctor 2>&1)
check "doctor reports a link that points elsewhere" \
  "$(grep -qE '^  claude-md-link +points elsewhere' <<<"$out"; echo $?)" "got: $out"
cfg_reset; "$cli" install claude-md >/dev/null 2>&1; out=$("$cli" doctor 2>&1)
check "doctor reports the stable link as ok after install" \
  "$(grep -qE "^  claude-md-link +ok " <<<"$out"; echo $?)" "got: $out"
cfg_reset; printf '%s\n@%s\n%s\n' "$ib" "$plugin_md" "$ie" > "$gmd"
out=$("$cli" doctor 2>&1)
check "doctor flags a block that still imports a versioned path" \
  "$(grep -qE '^  claude-md +versioned import' <<<"$out"; echo $?)" "got: $out"

# Content outside the managed block is preserved byte for byte.
cfg_reset
printf '@%s/other-rules.md\n%s\n@/cache/repo-intel/0.1.3/claude/CLAUDE.md\n%s\n' "$work" "$ib" "$ie" > "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
{ printf '@%s/other-rules.md\n' "$work"; expect_block "$CLAUDE_CONFIG_DIR"; } > "$work/expect.md"
check "a single @import line followed by the block keeps that line byte for byte" \
  "$([ $rc = 0 ] && cmp -s "$work/expect.md" "$gmd"; echo $?)" "rc=$rc got: $(od -c "$gmd" | head -8)"
cfg_reset
printf '# Rules\t \n\n  keep  spaces  \n%s\n@/v/0.1.2/claude/CLAUDE.md\n%s\n\nafter\nno final newline' "$ib" "$ie" > "$gmd"
"$cli" install claude-md >/dev/null 2>&1; rc=$?
{ printf '# Rules\t \n\n  keep  spaces  \n'; expect_block "$CLAUDE_CONFIG_DIR"; printf '\nafter\nno final newline'; } > "$work/expect.md"
check "content before and after the block is preserved byte for byte" \
  "$([ $rc = 0 ] && cmp -s "$work/expect.md" "$gmd"; echo $?)" "rc=$rc got: $(od -c "$gmd" | tail -5)"
cfg_reset

echo "session-start link hook"

link_hook="$here/hooks/repo-intel-link.sh"
hooks_session=$(jq -c '.hooks.SessionStart // []' "$hooks_json")
echo "$hooks_session" | jq -e 'length == 1 and (.[0].hooks | length) == 1
  and .[0].hooks[0].timeout == 5
  and .[0].hooks[0].command == "sh \"${CLAUDE_PLUGIN_ROOT}/hooks/repo-intel-link.sh\""' >/dev/null 2>&1
check "hooks.json registers one SessionStart hook running the link script (timeout 5)" $? "got: $hooks_session"

run_link_hook() { # plugin root (empty = unset); prints output, returns the hook's exit code
  # Unset runs from a dir that looks like a plugin root, so a hook falling back to $PWD would show.
  if [ -n "$1" ]; then CLAUDE_PLUGIN_ROOT=$1 sh "$link_hook" </dev/null 2>&1
  else (unset CLAUDE_PLUGIN_ROOT; cd "$work/plugin-new" && sh "$link_hook" </dev/null 2>&1); fi
}
mkdir -p "$work/plugin-new/claude"; printf 'new\n' > "$work/plugin-new/claude/CLAUDE.md"
new_md="$(cd "$work/plugin-new" && pwd -P)/claude/CLAUDE.md"  # the hook writes the physical path

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; ln -s "$work/plugin-old/claude/CLAUDE.md" "$stable"
out=$(run_link_hook "$work/plugin-new"); rc=$?
check "hook repoints an existing link to the current plugin, silently, exit 0" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ "$(readlink "$stable")" = "$new_md" ]; echo $?)" "rc=$rc out: $out link: $(ls -l "$stable")"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; ln -s "$work/gone/claude/CLAUDE.md" "$stable"
out=$(run_link_hook "$work/plugin-new"); rc=$?
check "hook repoints a dangling link" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ "$(readlink "$stable")" = "$new_md" ]; echo $?)" "rc=$rc out: $out"

cfg_reset
out=$(run_link_hook "$work/plugin-new"); rc=$?
check "hook creates nothing when there is no link" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ ! -e "$stable" ] && [ ! -L "$stable" ] && [ ! -e "$CLAUDE_CONFIG_DIR/repo-intel" ]; echo $?)" "rc=$rc out: $out"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; printf 'hand-written\n' > "$stable"
out=$(run_link_hook "$work/plugin-new"); rc=$?
check "hook leaves a regular file alone" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ ! -L "$stable" ] && [ "$(cat "$stable")" = hand-written ]; echo $?)" "rc=$rc out: $out"

cfg_reset; mkdir -p "$CLAUDE_CONFIG_DIR/repo-intel"; ln -s "$work/plugin-old/claude/CLAUDE.md" "$stable"
out=$(run_link_hook ""); rc=$?
check "hook is a no-op without CLAUDE_PLUGIN_ROOT" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ "$(readlink "$stable")" = "$work/plugin-old/claude/CLAUDE.md" ]; echo $?)" "rc=$rc out: $out"
mkdir -p "$work/empty-plugin/claude"
out=$(run_link_hook "$work/empty-plugin"); rc=$?
check "hook never points the link at a plugin root with no claude/CLAUDE.md" \
  "$([ $rc = 0 ] && [ -z "$out" ] && [ "$(readlink "$stable")" = "$work/plugin-old/claude/CLAUDE.md" ]; echo $?)" "rc=$rc out: $out"
cfg_reset

echo "native configuration reader"
mkdir -p "$work/native/bin" "$work/native/profile/plugins"
printf '%s\n' '{"plugins":{"repo-intel@kolezka":[{"scope":"user"}]}}' > "$work/native/profile/plugins/installed_plugins.json"
cat > "$work/native/bin/claude" <<'EOF'
#!/bin/sh
[ "$*" = 'plugin configure repo-intel@kolezka --json' ] || exit 2
jq -n --arg m "$(cat "$CLAUDE_CONFIG_DIR/model")" '{inputs:{tools:"graphify",backend:"openai",model:$m,base_url:"http://fixture.invalid/v1"}}'
EOF
chmod +x "$work/native/bin/claude"
for m in original "new model's literal \$HOME"; do
  printf '%s' "$m" > "$work/native/profile/model"
  out=$(CLAUDE_CONFIG_DIR="$work/native/profile" PATH="$work/native/bin:$PATH" "$cli" config --show); rc=$?
  check "installed plugin reads live inputs with model $m" \
    "$([ "$rc" = 0 ] && [ "$out" = "backend=openai model=$m base_url=http://fixture.invalid/v1 tools=graphify" ]; echo $?)" "rc=$rc got: $out"
done

echo "cli"

jq -e '.userConfig | keys == ["backend", "base_url", "codebase_memory", "codegraph", "graphify", "model", "qmd"]' "$here/.claude-plugin/plugin.json" >/dev/null 2>&1
check "plugin configuration exposes no credential options" $? "got: $(jq -c '.userConfig | keys' "$here/.claude-plugin/plugin.json" 2>/dev/null)"

out=$("$cli" help 2>&1)
check "help prints usage" "$(grep -q '^Usage: repo-intel' <<<"$out"; echo $?)" "got: $out"

r=$(new_repo cfg)
profile_options '{"backend":"litellm","model":"deepseek-v4-flash"}'
cp "$CLAUDE_CONFIG_DIR/settings.json" "$work/profile-before.json"
printf '{"llm":{"backend":"agent"}}\n' > "$r/.repo-intel.json"
cp "$r/.repo-intel.json" "$work/legacy-before.json"
out=$(cd "$r" && "$cli" config --backend ollama --model qwen3 2>&1); rc=$?
check "unscoped config write is rejected with plugin configure guidance and changes nothing" \
  "$([ "$rc" != 0 ] && grep -q '/plugin configure' <<< "$out" && cmp -s "$work/profile-before.json" "$CLAUDE_CONFIG_DIR/settings.json" && cmp -s "$work/legacy-before.json" "$r/.repo-intel.json"; echo $?)" "rc=$rc out: $out"
(cd "$r" && "$cli" config --global --backend ollama --model qwen3 >/dev/null 2>&1); rc=$?
check "config --global writes the XDG backend" \
  "$([ "$rc" = 0 ] && jq -e '.llm == {"backend":"ollama","model":"qwen3"}' "$XDG_CONFIG_HOME/repo-intel/config.json" >/dev/null 2>&1; echo $?)" "rc=$rc missing or wrong user config"
out=$(cd "$r" && "$cli" config --show 2>&1)
check "profile backend wins over global and legacy repo config" "$(grep -q 'backend=litellm' <<< "$out"; echo $?)" "got: $out"

r_other=$(new_repo cfg-other)
printf '{"tools":"codegraph","llm":{"backend":"ollama","model":"wrong"}}\n' > "$r_other/.repo-intel.json"
cp "$r_other/.repo-intel.json" "$work/legacy-other-before.json"
for repo in "$r" "$r_other"; do
  out=$(cd "$repo" && "$cli" config --show 2>&1); rc=$?
  check "legacy config is ignored in $repo" \
    "$([ "$rc" = 0 ] && grep -q 'backend=litellm' <<< "$out" && grep -q 'model=deepseek-v4-flash' <<< "$out" && grep -q ' tools=codegraph,graphify$' <<< "$out"; echo $?)" "rc=$rc out: $out"
done
check "different legacy files remain byte-for-byte unchanged" \
  "$(cmp -s "$work/legacy-before.json" "$r/.repo-intel.json" && cmp -s "$work/legacy-other-before.json" "$r_other/.repo-intel.json"; echo $?)" "legacy files changed"
r_empty=$(new_repo cfg-empty)
cp "$XDG_CONFIG_HOME/repo-intel/config.json" "$work/global-before.json"
for args in '--backend ollama' '--tools codegraph' '--model x' '--base-url http://example.invalid'; do
  # Deliberate word splitting supplies the CLI options in each case.
  out=$(cd "$r_empty" && "$cli" config $args 2>&1); rc=$?
  check "unscoped config $args rejects without creating repo config" \
    "$([ "$rc" != 0 ] && grep -q '/plugin configure' <<< "$out" && [ ! -e "$r_empty/.repo-intel.json" ] && cmp -s "$work/profile-before.json" "$CLAUDE_CONFIG_DIR/settings.json" && cmp -s "$work/global-before.json" "$XDG_CONFIG_HOME/repo-intel/config.json"; echo $?)" "rc=$rc out: $out"
done

rm -f "$work/graphify.log"
(cd "$r" && "$cli" build >/dev/null 2>&1); rc=$?
check "build passes the profile backend and model to graphify extract" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --backend litellm --model deepseek-v4-flash' "$work/graphify.log"; echo $?)" "rc=$rc got: $(cat "$work/graphify.log" 2>/dev/null)"
rm -f "$work/graphify.log"
(cd "$r_other" && "$cli" build >/dev/null 2>&1); rc=$?
check "build ignores another repo's legacy options and preserves both files" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --backend litellm --model deepseek-v4-flash' "$work/graphify.log" && cmp -s "$work/legacy-before.json" "$r/.repo-intel.json" && cmp -s "$work/legacy-other-before.json" "$r_other/.repo-intel.json"; echo $?)" "rc=$rc argv: $(cat "$work/graphify.log" 2>/dev/null)"

printf '%s\n' '{"pluginConfigs":{"repo-intel@other":{"options":{"backend":"ollama","model":"wrong","tools":"codegraph"}},"repo-intel@kolezka":{"options":{"backend":"litellm","model":"deepseek-v4-flash"}}}}' > "$CLAUDE_CONFIG_DIR/settings.json"
mkdir -p "$work/other-profile"
printf '%s\n' '{"pluginConfigs":{"repo-intel@kolezka":{"options":{"backend":"agent","tools":"graphify"}}}}' > "$work/other-profile/settings.json"
out=$(cd "$r" && "$cli" config --show 2>&1); rc=$?
check "selected marketplace entry wins over unrelated entry and profile" \
  "$([ "$rc" = 0 ] && grep -q 'backend=litellm' <<< "$out" && grep -q 'model=deepseek-v4-flash' <<< "$out" && grep -q ' tools=codegraph,graphify$' <<< "$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$r" && CLAUDE_CONFIG_DIR="$work/other-profile" "$cli" config --show 2>&1); rc=$?
check "CLAUDE_CONFIG_DIR selects a different profile" \
  "$([ "$rc" = 0 ] && grep -q 'backend=agent' <<< "$out" && grep -q ' tools=graphify$' <<< "$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$r" && unset CLAUDE_CONFIG_DIR && "$cli" config --show 2>&1); rc=$?
check "unset CLAUDE_CONFIG_DIR defaults to HOME profile" \
  "$([ "$rc" = 0 ] && grep -q 'backend=litellm' <<< "$out" && grep -q 'model=deepseek-v4-flash' <<< "$out"; echo $?)" "rc=$rc out: $out"

rm -f "$work/graphify.log" "$XDG_CONFIG_HOME/repo-intel/config.json" "$CLAUDE_CONFIG_DIR/settings.json"
r2=$(new_repo nocfg)
(cd "$r2" && "$cli" build >/dev/null 2>&1); rc=$?
check "build without a backend never calls an LLM" "$([ "$rc" = 0 ] && grep -qx 'extract . --code-only' "$work/graphify.log"; echo $?)" "rc=$rc got: $(cat "$work/graphify.log" 2>/dev/null)"
check "code-only build writes no build marker" "$([ ! -e "$r2/graphify-out/.repo-intel-built" ]; echo $?)" "marker written for a code-only build"

r3=$(new_repo mixed)
profile_options '{"backend":"litellm"}'
printf '{"llm":{"backend":"ollama","model":"qwen3","base_url":"http://global.invalid"}}' > "$XDG_CONFIG_HOME/repo-intel/config.json"
rm -f "$work/graphify.log" "$work/ollama-host.log"
(cd "$r3" && "$cli" build >/dev/null 2>&1); rc=$?
check "profile backend does not inherit global model or base URL" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --backend litellm' "$work/graphify.log" && grep -qx '' "$work/ollama-host.log"; echo $?)" "rc=$rc argv: $(cat "$work/graphify.log" 2>/dev/null) host: $(cat "$work/ollama-host.log" 2>/dev/null)"
profile_options '{"backend":"litellm","model":"deepseek-v4-flash","base_url":"http://profile.invalid"}'
rm -f "$work/graphify.log" "$work/ollama-host.log"
(cd "$r3" && REPO_INTEL_BACKEND=ollama "$cli" build >/dev/null 2>&1); rc=$?
check "env backend ignores profile model and base URL" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --max-concurrency 1 --backend ollama' "$work/graphify.log" && grep -qx '' "$work/ollama-host.log"; echo $?)" "rc=$rc argv: $(cat "$work/graphify.log" 2>/dev/null) host: $(cat "$work/ollama-host.log" 2>/dev/null)"
rm -f "$work/graphify.log" "$work/ollama-host.log"
out=$(cd "$r3" && REPO_INTEL_BACKEND=ollama REPO_INTEL_MODEL=env-model "$cli" config --show 2>&1); rc=$?
check "config --show reports the env backend and model without a profile URL" \
  "$([ "$rc" = 0 ] && grep -q 'backend=ollama' <<< "$out" && grep -q 'model=env-model' <<< "$out" && grep -q 'base_url= ' <<< "$out"; echo $?)" "rc=$rc out: $out"
(cd "$r3" && REPO_INTEL_BACKEND=ollama REPO_INTEL_MODEL=env-model OLLAMA_HOST=http://native.invalid:11434 "$cli" build >/dev/null 2>&1); rc=$?
check "env backend leaves the native OLLAMA_HOST available to graphify" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --max-concurrency 1 --backend ollama --model env-model' "$work/graphify.log" && grep -qxF 'http://native.invalid:11434' "$work/ollama-host.log"; echo $?)" "rc=$rc argv: $(cat "$work/graphify.log" 2>/dev/null) host: $(cat "$work/ollama-host.log" 2>/dev/null)"
printf '%s\n' '{"pluginConfigs":{"repo-intel@other":{"options":{"backend":"litellm","model":"wrong"}}}}' > "$CLAUDE_CONFIG_DIR/settings.json"
out=$(cd "$r3" && "$cli" config --show 2>&1); rc=$?
check "unrelated marketplace entry does not mask global backend" \
  "$([ "$rc" = 0 ] && grep -q 'backend=ollama' <<< "$out" && grep -q 'model=qwen3' <<< "$out" && grep -q 'base_url=http://global.invalid' <<< "$out"; echo $?)" "rc=$rc out: $out"
rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"

profile_options '{"backend":"ollama","model":"qwen3","base_url":"http://profile.invalid:11434"}'
rm -f "$work/graphify.log" "$work/ollama-host.log"
(cd "$r2" && "$cli" build --full >/dev/null 2>&1); rc=$?
check "build throttles ollama, forwards its URL and --full forces a rescan" \
  "$([ "$rc" = 0 ] && grep -qx 'extract . --force --max-concurrency 1 --backend ollama --model qwen3' "$work/graphify.log" && grep -qxF 'http://profile.invalid:11434' "$work/ollama-host.log"; echo $?)" "rc=$rc argv: $(cat "$work/graphify.log" 2>/dev/null) host: $(cat "$work/ollama-host.log" 2>/dev/null)"
git -C "$r2" rev-parse HEAD > "$work/head"
cmp -s "$work/head" "$r2/graphify-out/.repo-intel-built"
check "build records the commit it was built from" $? "missing or wrong $r2/graphify-out/.repo-intel-built"
rm -f "$CLAUDE_CONFIG_DIR/settings.json"

# graphify indexes Svelte itself, so build must not hide .svelte files from it.
svelte1=$(new_repo svelte1); mkdir -p "$svelte1/src"
printf '<script>let x = 1;</script>\n' > "$svelte1/src/App.svelte"
git -C "$svelte1" add -A && git -C "$svelte1" -c user.email=t@t -c user.name=t commit -qm "add svelte"
(cd "$svelte1" && "$cli" build >/dev/null 2>&1)
check "build leaves .svelte files visible to graphify (no .graphifyignore written)" \
  "$([ ! -e "$svelte1/.graphifyignore" ]; echo $?)" "got: $(cat "$svelte1/.graphifyignore" 2>/dev/null)"

svelte2=$(new_repo svelte-existing-ignore); mkdir -p "$svelte2/src"
printf '<script>let x = 1;</script>\n' > "$svelte2/src/App.svelte"
printf 'node_modules/\n*.svelte\n' > "$svelte2/.graphifyignore"
cp "$svelte2/.graphifyignore" "$work/svelte2.ignore"
git -C "$svelte2" add -A && git -C "$svelte2" -c user.email=t@t -c user.name=t commit -qm "add svelte"
(cd "$svelte2" && "$cli" build >/dev/null 2>&1)
cmp -s "$svelte2/.graphifyignore" "$work/svelte2.ignore"
check "build leaves a user's .graphifyignore untouched" $? "got: $(cat "$svelte2/.graphifyignore" 2>/dev/null)"
out=$(cd "$svelte2" && "$cli" doctor 2>&1)
check "doctor points out a *.svelte rule that hides Svelte from graphify" \
  "$(grep -qE '^  graphifyignore +\*\.svelte is excluded' <<<"$out"; echo $?)" "got: $out"
out=$(cd "$svelte1" && "$cli" doctor 2>&1)
check "doctor says nothing about .graphifyignore without that rule" "$(! grep -q graphifyignore <<<"$out"; echo $?)" "got: $out"

cat > "$CLAUDE_CONFIG_DIR/settings.json" <<'EOF'
{"model":"x","hooks":{
 "PreToolUse":[{"matcher":"Bash|Grep","hooks":[{"type":"command","command":"graphify hook-guard search"}]},
               {"matcher":"Edit","hooks":[{"type":"command","command":"keep-me"}]}],
 "UserPromptSubmit":[{"hooks":[{"type":"command","command":"codegraph prompt-hook"},{"type":"command","command":"other"}]}],
 "Stop":[{"hooks":[{"type":"command","command":"stop-hook"}]}]}}
EOF
before=$(cat "$CLAUDE_CONFIG_DIR/settings.json")
"$cli" migrate-hooks >/dev/null 2>&1
check "migrate-hooks is a dry run by default" "$([ "$before" = "$(cat "$CLAUDE_CONFIG_DIR/settings.json")" ]; echo $?)" "settings changed"
"$cli" migrate-hooks --apply >/dev/null 2>&1
jq -e '.model == "x"
  and ([.hooks[][] .hooks[].command] | sort == ["keep-me","other","stop-hook"])
  and (.hooks.PreToolUse | length == 1)' "$CLAUDE_CONFIG_DIR/settings.json" >/dev/null 2>&1
check "migrate-hooks --apply removes only the replaced hooks" $? "got: $(cat "$CLAUDE_CONFIG_DIR/settings.json")"
ls "$CLAUDE_CONFIG_DIR"/settings.json.bak-repo-intel-* >/dev/null 2>&1
check "migrate-hooks keeps a backup" $? "no backup file"

rm -f "$CLAUDE_CONFIG_DIR"/settings.json*
mkdir -p "$work/dotfiles"
printf '{"hooks":{"PreToolUse":[{"matcher":"Read","hooks":[{"type":"command","command":"/Users/x/.local/bin/graphify hook-guard read"}]}],"UserPromptSubmit":[{"hooks":[{"type":"command","command":"npx codegraph prompt-hook"}]}]}}' > "$work/dotfiles/settings.json"
ln -s "$work/dotfiles/settings.json" "$CLAUDE_CONFIG_DIR/settings.json"
out=$("$cli" migrate-hooks 2>&1)
check "migrate-hooks finds path-qualified and npx commands" "$(grep -q 'hook-guard read' <<<"$out" && grep -q 'npx codegraph prompt-hook' <<<"$out"; echo $?)" "got: $out"
"$cli" migrate-hooks --apply >/dev/null 2>&1
check "migrate-hooks keeps a symlinked settings.json a symlink" "$([ -L "$CLAUDE_CONFIG_DIR/settings.json" ]; echo $?)" "symlink replaced"
jq -e '.hooks == {}' "$work/dotfiles/settings.json" >/dev/null 2>&1
check "migrate-hooks edits the symlink target" $? "got: $(cat "$work/dotfiles/settings.json")"

# Only a command that IS the old hook goes; one that merely mentions it, or chains
# something else after it, is the user's and stays.
rm -f "$CLAUDE_CONFIG_DIR"/settings.json*
cat > "$CLAUDE_CONFIG_DIR/settings.json" <<'EOF'
{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[
  {"type":"command","command":"graphify hook-guard search"},
  {"type":"command","command":"uvx graphify hook-guard search"},
  {"type":"command","command":"npx -y @colbymchenry/codegraph prompt-hook"},
  {"type":"command","command":"printf \"the old graphify hook-guard was retired\""},
  {"type":"command","command":"graphify hook-guard search && notify-me"},
  {"type":"command","command":"my-wrapper codegraph prompt-hook"}]}]}}
EOF
chmod 600 "$CLAUDE_CONFIG_DIR/settings.json"
umask_before=$(umask); umask 022
"$cli" migrate-hooks --apply >/dev/null 2>&1
umask "$umask_before"
jq -e '[.hooks.PreToolUse[].hooks[].command] == ["printf \"the old graphify hook-guard was retired\"",
  "graphify hook-guard search && notify-me", "my-wrapper codegraph prompt-hook"]' "$CLAUDE_CONFIG_DIR/settings.json" >/dev/null 2>&1
check "migrate-hooks --apply removes standalone invocations only, never commands that mention them" $? \
  "got: $(jq -c '[.hooks.PreToolUse[].hooks[].command]' "$CLAUDE_CONFIG_DIR/settings.json" 2>&1)"
mode=$(stat -c %a "$CLAUDE_CONFIG_DIR/settings.json" 2>/dev/null || stat -f %Lp "$CLAUDE_CONFIG_DIR/settings.json")
check "migrate-hooks --apply keeps settings.json's file mode (0600)" "$([ "$mode" = 600 ]; echo $?)" "got mode $mode"

echo "install"

rm -f "$work/uv.log"
out=$(PATH=$(install_path bin-uv fakebin) "$cli" install graphify 2>&1)
check "uv present: installs the latest, upgrading over an existing fake graphify" \
  "$(grep -qxF 'tool install graphifyy[all]@latest' "$work/uv.log" 2>/dev/null; echo $?)" "got: $(cat "$work/uv.log" 2>/dev/null); output: $out"

rm -f "$work/pipx.log" "$work/pipx.list"
out=$(PATH=$(install_path bin-pipx) "$cli" install graphify 2>&1)
check "pipx present, graphify absent: pipx install --force with [all]" \
  "$(grep -qxF 'install --force graphifyy[all]' "$work/pipx.log" 2>/dev/null; echo $?)" "got: $(cat "$work/pipx.log" 2>/dev/null); output: $out"

# pipx upgrade keeps the first install's extras, so a managed venv without [all] must be rebuilt.
rm -f "$work/pipx.log"
printf 'graphifyy 0.9.0\n' > "$work/pipx.list"
out=$(PATH=$(install_path bin-pipx fakebin) "$cli" install graphify 2>&1)
check "pipx already manages graphifyy: reinstall with [all], never a bare upgrade" \
  "$(grep -qxF 'install --force graphifyy[all]' "$work/pipx.log" && ! grep -q '^upgrade' "$work/pipx.log"; echo $?)" "got: $(cat "$work/pipx.log" 2>/dev/null); output: $out"
rm -f "$work/pipx.list"

rm -f "$work/pnpm.log"
out=$(PATH=$(install_path bin-pnpm fakebin) "$cli" install codegraph 2>&1)
check "pnpm present: add -g codegraph@latest" \
  "$(grep -qx 'add -g @colbymchenry/codegraph@latest' "$work/pnpm.log" 2>/dev/null; echo $?)" "got: $(cat "$work/pnpm.log" 2>/dev/null); output: $out"

rm -f "$work/npm.log"
out=$(PATH=$(install_path bin-npm fakebin) "$cli" install codegraph 2>&1)
check "pnpm absent, npm present: install -g codegraph@latest" \
  "$(grep -qx 'install -g @colbymchenry/codegraph@latest' "$work/npm.log" 2>/dev/null; echo $?)" "got: $(cat "$work/npm.log" 2>/dev/null); output: $out"

touch "$work/uv.fail"
PATH=$(install_path bin-uv fakebin) "$cli" install graphify >/dev/null 2>&1
rc=$?
check "a failing installer makes repo-intel install exit nonzero" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"
rm -f "$work/uv.fail"
echo "bump-version"

bv_plugin() { # extra fields as JSON, defaults to {} -> writes $work/bump/plugin.json
  mkdir -p "$work/bump"
  jq -cn --arg v "$1" --argjson extra "${2:-{\}}" '{name: "repo-intel", version: $v} + $extra' > "$work/bump/plugin.json"
  printf '%s' "$work/bump/plugin.json"
}

pf=$(bv_plugin "0.1.0" '{"description":"d","keywords":["a","b"]}')
out=$("$bump" patch "$pf" 2>&1)
check "patch bump prints the new version" "$([ "$out" = 0.1.1 ]; echo $?)" "got: $out"
jq -e '.version == "0.1.1"' "$pf" >/dev/null 2>&1
check "patch bump writes the new version" $? "got: $(cat "$pf")"
jq -e '.description == "d" and .keywords == ["a","b"] and .name == "repo-intel"' "$pf" >/dev/null 2>&1
check "patch bump leaves other fields untouched" $? "got: $(cat "$pf")"

pf=$(bv_plugin "1.2.3")
"$bump" minor "$pf" >/dev/null 2>&1
jq -e '.version == "1.3.0"' "$pf" >/dev/null 2>&1
check "minor bump resets patch to 0" $? "got: $(cat "$pf")"

pf=$(bv_plugin "1.2.3")
"$bump" major "$pf" >/dev/null 2>&1
jq -e '.version == "2.0.0"' "$pf" >/dev/null 2>&1
check "major bump resets minor and patch to 0" $? "got: $(cat "$pf")"

pf=$(bv_plugin "1.0.0")
"$bump" bogus "$pf" >/dev/null 2>&1
check "invalid bump type fails nonzero" "$([ "$?" != 0 ]; echo $?)" "exit 0"
jq -e '.version == "1.0.0"' "$pf" >/dev/null 2>&1
check "invalid bump type leaves the file untouched" $? "got: $(cat "$pf")"

pf=$(bv_plugin "1.2")
"$bump" patch "$pf" >/dev/null 2>&1
check "non-semver version fails nonzero" "$([ "$?" != 0 ]; echo $?)" "exit 0"
jq -e '.version == "1.2"' "$pf" >/dev/null 2>&1
check "non-semver version leaves the file untouched" $? "got: $(cat "$pf")"

mkdir -p "$work/bump-dsh/.claude-plugin" "$work/bump-dsh/dsh"
jq -n '{name: "repo-intel", version: "0.4.2"}' > "$work/bump-dsh/.claude-plugin/plugin.json"
jq -n '{name: "@kolezka/repo-intel-dsh", version: "0.4.2", dependencies: {"claude-plugin-dsh": "0.1.0"}}' > "$work/bump-dsh/dsh/package.json"
"$bump" patch "$work/bump-dsh/.claude-plugin/plugin.json" >/dev/null 2>&1
jq -e '.version == "0.4.3" and .dependencies["claude-plugin-dsh"] == "0.1.0"' "$work/bump-dsh/dsh/package.json" >/dev/null 2>&1
check "bump also moves the DSH adapter manifest to the new version" $? "got: $(cat "$work/bump-dsh/dsh/package.json")"

# ---------------------------------------------------------------------------
# build's exit-status contract (fix/build-exit-status). Kept as its own
# section: graph.json presence/validity, the partial-parse count and --strict.
# ---------------------------------------------------------------------------
echo "build exit status"

repo=$(new_repo build-ok)
(cd "$repo" && "$cli" build >/dev/null 2>&1); rc=$?
check "build exits 0 on a normal graphify run" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

repo=$(new_repo build-fail)
echo 1 > "$work/graphify.exit"
(cd "$repo" && "$cli" build >/dev/null 2>&1); rc=$?
check "graphify exiting nonzero makes build exit nonzero" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"
rm -f "$work/graphify.exit"

repo=$(new_repo build-nograph)
touch "$work/graphify.no-graph"
(cd "$repo" && "$cli" build >/dev/null 2>&1); rc=$?
check "graphify exits 0 but writes no graph.json: build exits nonzero" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"
rm -f "$work/graphify.no-graph"

repo=$(new_repo build-badjson)
touch "$work/graphify.bad-json"
(cd "$repo" && "$cli" build >/dev/null 2>&1); rc=$?
check "invalid graph.json makes build exit nonzero" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"
check "invalid graph.json: no build marker written" "$([ ! -e "$repo/graphify-out/.repo-intel-built" ]; echo $?)" "marker written despite invalid graph.json"
rm -f "$work/graphify.bad-json"

printf 'warning: 3 file(s) had syntax errors and may be partially extracted: A.svelte (first error at line 1, no symbols extracted), B.svelte (first error at line 1, no symbols extracted), C.svelte (first error at line 1, 1 symbol(s) extracted)\n' > "$work/graphify.warn"

repo=$(new_repo build-warn)
res=$(cd "$repo" && "$cli" build 2>&1); rc=$?
check "a partial-parse warning still exits 0 by default" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"
grep -q 'graphify: 3 file(s) could not be fully parsed' <<<"$res"
check "default build prints the partial-parse count" $? "got: $res"

repo=$(new_repo build-warn-strict)
(cd "$repo" && "$cli" build --strict >/dev/null 2>&1); rc=$?
check "--strict fails the build on a partial-parse warning" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"

rm -f "$work/graphify.warn"

repo=$(new_repo build-flags-a)
(cd "$repo" && "$cli" build --strict --full >/dev/null 2>&1); rc=$?
check "--strict --full is accepted" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

repo=$(new_repo build-flags-b)
(cd "$repo" && "$cli" build --full --strict >/dev/null 2>&1); rc=$?
check "--full --strict is accepted" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

repo=$(new_repo build-badflag)
res=$(cd "$repo" && "$cli" build --bogus 2>&1); rc=$?
check "an unknown build flag fails" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc"
grep -q 'Usage: repo-intel' <<<"$res"
check "an unknown build flag prints usage" $? "got: $res"

echo "instructions"

r=$(new_repo instr-cg); mkdir -p "$r/.codegraph"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "info line reports CLAUDE.md added" "$(grep -qx 'repo-intel: CLAUDE.md: added' <<<"$out"; echo $?)" "got: $out"
check "info line reports AGENTS.md added" "$(grep -qx 'repo-intel: AGENTS.md: added' <<<"$out"; echo $?)" "got: $out"
grep -qF '<!-- repo-intel:begin -->' "$r/CLAUDE.md" && grep -qF '<!-- repo-intel:end -->' "$r/CLAUDE.md"
check "codegraph-only: CLAUDE.md gets the managed block" $? "got: $(cat "$r/CLAUDE.md" 2>/dev/null)"
grep -qF '<!-- repo-intel:begin -->' "$r/AGENTS.md"
check "codegraph-only: AGENTS.md gets the managed block too" $? "got: $(cat "$r/AGENTS.md" 2>/dev/null)"
grep -q 'codegraph_explore' "$r/AGENTS.md"
check "codegraph-only: codegraph section is present" $? "got: $(cat "$r/AGENTS.md")"
grep -q 'graphify query' "$r/AGENTS.md"
check "codegraph-only: graphify section is absent" "$([ $? != 0 ]; echo $?)" "graphify section should not be there"
printf '%s\n@AGENTS.md\n%s\n' '<!-- repo-intel:begin -->' '<!-- repo-intel:end -->' > "$work/instr-cg-claude-want"
cmp -s "$r/CLAUDE.md" "$work/instr-cg-claude-want"
check "separate files: CLAUDE.md's block only imports AGENTS.md, no duplicated note" $? "got: $(cat "$r/CLAUDE.md")"

r=$(new_repo instr-both); mkdir -p "$r/.codegraph" "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
grep -q 'codegraph_explore' "$r/AGENTS.md"
check "both graphs: codegraph section is present" $? "got: $(cat "$r/AGENTS.md")"
grep -q 'graphify query' "$r/AGENTS.md"
check "both graphs: graphify section is present" $? "got: $(cat "$r/AGENTS.md")"
grep -q 'graphify query\|codegraph_explore' "$r/CLAUDE.md"
check "both graphs: CLAUDE.md does not repeat the note" "$([ $? != 0 ]; echo $?)" "got: $(cat "$r/CLAUDE.md")"

cp "$r/CLAUDE.md" "$work/instr-both-claude-before"
cp "$r/AGENTS.md" "$work/instr-both-agents-before"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "rerun with no change in graph presence reports unchanged" \
  "$(grep -qx 'repo-intel: CLAUDE.md: unchanged' <<<"$out" && grep -qx 'repo-intel: AGENTS.md: unchanged' <<<"$out"; echo $?)" "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-both-claude-before" && cmp -s "$r/AGENTS.md" "$work/instr-both-agents-before"
check "rerun with no change leaves file content identical" $? "content changed"

r=$(new_repo instr-update); mkdir -p "$r/.codegraph"
printf 'BEFORE line\n' > "$r/AGENTS.md"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
printf '%s\nAFTER line\n' "$(cat "$r/AGENTS.md")" > "$r/AGENTS.md"
mkdir -p "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "adding a second graph updates the block" "$(grep -qx 'repo-intel: AGENTS.md: updated' <<<"$out"; echo $?)" "got: $out"
grep -qxF 'BEFORE line' "$r/AGENTS.md"
check "update preserves content before the block" $? "got: $(cat "$r/AGENTS.md")"
grep -qxF 'AFTER line' "$r/AGENTS.md"
check "update preserves content after the block" $? "got: $(cat "$r/AGENTS.md")"
grep -q 'graphify query' "$r/AGENTS.md"
check "update adds the newly available graphify section" $? "got: $(cat "$r/AGENTS.md")"

r=$(new_repo instr-nograph)
out=$(cd "$r" && "$cli" instructions 2>&1)
check "no graph: nothing created, info says no graph found" \
  "$([ ! -e "$r/CLAUDE.md" ] && [ ! -e "$r/AGENTS.md" ] && grep -qx 'repo-intel: CLAUDE.md: no graph found' <<<"$out"; echo $?)" "got: $out; CLAUDE.md exists: $([ -e "$r/CLAUDE.md" ] && echo yes || echo no)"

r=$(new_repo instr-symlink); mkdir -p "$r/.codegraph"
printf 'shared notes\n' > "$r/AGENTS.md"
ln -s AGENTS.md "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "symlinked CLAUDE.md -> AGENTS.md: one shared info line" \
  "$(grep -qx 'repo-intel: CLAUDE.md, AGENTS.md (same file): added' <<<"$out"; echo $?)" "got: $out"
check "symlinked CLAUDE.md -> AGENTS.md: CLAUDE.md stays a symlink" "$([ -L "$r/CLAUDE.md" ]; echo $?)" "symlink replaced by a regular file"
grep -qF 'shared notes' "$r/AGENTS.md" && grep -qF '<!-- repo-intel:begin -->' "$r/AGENTS.md"
check "symlinked CLAUDE.md -> AGENTS.md: the shared file has both the old content and the block" $? "got: $(cat "$r/AGENTS.md")"
grep -q 'codegraph_explore' "$r/AGENTS.md" && ! grep -qxF '@AGENTS.md' "$r/AGENTS.md"
check "symlinked CLAUDE.md -> AGENTS.md: the shared file gets the full note, not a self-import" $? "got: $(cat "$r/AGENTS.md")"

echo "instructions: CLAUDE.md imports AGENTS.md"

r=$(new_repo instr-migrate); mkdir -p "$r/.codegraph"
printf 'mine\n\n%s\n## Code graphs\n\nold full note\n%s\n' '<!-- repo-intel:begin -->' '<!-- repo-intel:end -->' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "an old full block in CLAUDE.md is replaced by the import" \
  "$(grep -qx 'repo-intel: CLAUDE.md: updated' <<<"$out"; echo $?)" "got: $out"
printf 'mine\n\n%s\n@AGENTS.md\n%s\n' '<!-- repo-intel:begin -->' '<!-- repo-intel:end -->' > "$work/instr-migrate-want"
cmp -s "$r/CLAUDE.md" "$work/instr-migrate-want"
check "migrated CLAUDE.md keeps its own content and holds only the import" $? "got: $(cat "$r/CLAUDE.md")"

r=$(new_repo instr-own-import); mkdir -p "$r/.codegraph"
printf '@AGENTS.md\n\nmore notes\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-own-import.orig"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "CLAUDE.md that already imports AGENTS.md: reported, not given a block" \
  "$(grep -qx 'repo-intel: CLAUDE.md: unchanged (already imports AGENTS.md)' <<<"$out"; echo $?)" "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-own-import.orig"
check "CLAUDE.md that already imports AGENTS.md: left byte for byte untouched" $? "got: $(cat "$r/CLAUDE.md")"
grep -qF '<!-- repo-intel:begin -->' "$r/AGENTS.md"
check "CLAUDE.md that already imports AGENTS.md: AGENTS.md still gets the note" $? "got: $(cat "$r/AGENTS.md" 2>/dev/null)"
out=$(cd "$r" && "$cli" doctor 2>&1)
grep -qE '^  instructions +present$' <<<"$out"
check "doctor counts a hand-written @AGENTS.md import as present" $? "got: $out"

r=$(new_repo instr-own-import-old-block); mkdir -p "$r/.codegraph"
printf '@./AGENTS.md\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-own-import-old-block.orig"
printf '\n%s\nold full note\n%s\n' '<!-- repo-intel:begin -->' '<!-- repo-intel:end -->' >> "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a hand-written import plus an old block: the now redundant block is removed" \
  "$(grep -qx 'repo-intel: CLAUDE.md: removed (already imports AGENTS.md)' <<<"$out"; echo $?)" "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-own-import-old-block.orig"
check "a hand-written import plus an old block: only the import is left" $? "got: $(cat "$r/CLAUDE.md")"

r=$(new_repo instr-fenced-import); mkdir -p "$r/.codegraph"
printf 'Example:\n\n```\n@AGENTS.md\n```\n' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "an @AGENTS.md line inside a code fence is not taken as an import" \
  "$(grep -qx 'repo-intel: CLAUDE.md: added' <<<"$out"; echo $?)" "got: $out"

r=$(new_repo instr-remove); mkdir -p "$r/.codegraph"
printf 'My own CLAUDE.md notes.\n\nSecond paragraph.\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-remove-orig"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
out=$(cd "$r" && "$cli" instructions --remove 2>&1)
check "--remove reports removed" "$(grep -qx 'repo-intel: CLAUDE.md: removed' <<<"$out"; echo $?)" "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-remove-orig"
check "--remove restores the original content exactly" $? "got: $(cat "$r/CLAUDE.md")"
check "--remove never deletes AGENTS.md itself" "$([ -e "$r/AGENTS.md" ]; echo $?)" "AGENTS.md is gone"

r=$(new_repo instr-remove-untouched)
printf 'nothing to remove here\n' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions --remove 2>&1)
check "--remove on a file with no block leaves it untouched" \
  "$(grep -qx 'repo-intel: CLAUDE.md: unchanged' <<<"$out" && grep -qxF 'nothing to remove here' "$r/CLAUDE.md"; echo $?)" "got: $out"

r=$(new_repo instr-setup)
rm -f "$work/uv.log" "$work/pnpm.log"
out=$(cd "$r" && "$cli" setup 2>&1); rc=$?
check "setup runs install, build and instructions in order without failing" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc; output: $out"
check "setup installs the latest graphify[all] and codegraph itself, no separate install step" \
  "$(grep -qxF 'tool install graphifyy[all]@latest' "$work/uv.log" 2>/dev/null && grep -qx 'add -g @colbymchenry/codegraph@latest' "$work/pnpm.log" 2>/dev/null; echo $?)" \
  "uv: $(cat "$work/uv.log" 2>/dev/null); pnpm: $(cat "$work/pnpm.log" 2>/dev/null)"
r2=$(new_repo setup-offpath)
mkdir -p "$work/bin-offpath"; ln -sf "$(command -v jq)" "$work/bin-offpath/jq"; ln -sf "$(command -v git)" "$work/bin-offpath/git"
out=$(cd "$r2" && PATH=$(install_path bin-offpath bin-uv bin-pnpm) "$cli" setup 2>&1); rc=$?
check "setup names PATH when an installer succeeds but leaves the binary off PATH" \
  "$([ $rc != 0 ] && grep -q 'not on PATH after installing it' <<<"$out" && [ ! -e "$r2/.gitignore" ]; echo $?)" "rc=$rc out: $out"
grep -qF '<!-- repo-intel:begin -->' "$r/CLAUDE.md" 2>/dev/null
check "setup writes the managed block into CLAUDE.md" $? "got: $(cat "$r/CLAUDE.md" 2>/dev/null)"
grep -qF '<!-- repo-intel:begin -->' "$r/AGENTS.md" 2>/dev/null
check "setup writes the managed block into AGENTS.md" $? "got: $(cat "$r/AGENTS.md" 2>/dev/null)"

rsetup=$(new_repo instr-doctor)
out=$(cd "$rsetup" && "$cli" doctor 2>&1)
grep -qE '^  instructions +n/a \(no graph yet\)$' <<<"$out"
check "doctor reports instructions n/a when there is no graph at all" $? "got: $out"
mkdir -p "$rsetup/.codegraph"
out=$(cd "$rsetup" && "$cli" doctor 2>&1)
grep -qE '^  instructions +missing \(run: repo-intel instructions\)$' <<<"$out"
check "doctor reports instructions missing once a graph exists but the block does not" $? "got: $out"
(cd "$rsetup" && "$cli" instructions >/dev/null 2>&1)
out=$(cd "$rsetup" && "$cli" doctor 2>&1)
grep -qE '^  instructions +present$' <<<"$out"
check "doctor reports instructions present after they are written" $? "got: $out"
check "doctor's exit status is unaffected by the instructions line" "$(cd "$rsetup" && "$cli" doctor >/dev/null 2>&1; echo $?)" ""

echo "instructions: CRLF files"

r=$(new_repo instr-crlf); mkdir -p "$r/.codegraph"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
awk '{printf "%s\r\n", $0}' "$r/AGENTS.md" > "$r/AGENTS.md.crlf" && mv "$r/AGENTS.md.crlf" "$r/AGENTS.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a CRLF-converted file: rerun recognises the existing block instead of duplicating it" \
  "$(grep -qx 'repo-intel: AGENTS.md: unchanged' <<<"$out"; echo $?)" "got: $out"
begins=$(grep -cF '<!-- repo-intel:begin -->' "$r/AGENTS.md")
check "a CRLF-converted file: still has exactly one begin marker" "$([ "$begins" = 1 ]; echo $?)" "got $begins begin markers"

r=$(new_repo instr-crlf-update); mkdir -p "$r/.codegraph"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
awk '{printf "%s\r\n", $0}' "$r/AGENTS.md" > "$r/AGENTS.md.crlf" && mv "$r/AGENTS.md.crlf" "$r/AGENTS.md"
mkdir -p "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a CRLF-converted file: adding a second graph updates, not duplicates, the block" \
  "$(grep -qx 'repo-intel: AGENTS.md: updated' <<<"$out"; echo $?)" "got: $out"
begins=$(grep -cF '<!-- repo-intel:begin -->' "$r/AGENTS.md")
check "a CRLF-converted file: update still leaves exactly one begin marker" "$([ "$begins" = 1 ]; echo $?)" "got $begins begin markers"
line=$(grep -F 'Refresh when stale' "$r/AGENTS.md")
check "a CRLF-converted file: the rewritten block keeps CRLF line endings" "$([[ $line == *$'\r' ]]; echo $?)" "got line without trailing CR: $(printf '%s' "$line" | od -c | head -3)"

echo "instructions: --remove symmetry"

r=$(new_repo instr-sep-blank); mkdir -p "$r/.codegraph"
printf 'a\n\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-sep-blank.orig"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
(cd "$r" && "$cli" instructions --remove >/dev/null 2>&1)
cmp -s "$r/CLAUDE.md" "$work/instr-sep-blank.orig"
check "remove exactly restores a file that already ended in a blank line (a\\n\\n)" $? \
  "got: $(cat -A "$r/CLAUDE.md" 2>/dev/null); want: $(cat -A "$work/instr-sep-blank.orig" 2>/dev/null)"

r=$(new_repo instr-sep-single); mkdir -p "$r/.codegraph"
printf 'a\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-sep-single.orig"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
(cd "$r" && "$cli" instructions --remove >/dev/null 2>&1)
cmp -s "$r/CLAUDE.md" "$work/instr-sep-single.orig"
check "remove exactly restores a file with a single trailing newline (a\\n)" $? \
  "got: $(cat -A "$r/CLAUDE.md" 2>/dev/null); want: $(cat -A "$work/instr-sep-single.orig" 2>/dev/null)"

r=$(new_repo instr-sep-none); mkdir -p "$r/.codegraph"
printf 'a' > "$r/CLAUDE.md"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
(cd "$r" && "$cli" instructions --remove >/dev/null 2>&1)
printf 'a\n' > "$work/instr-sep-none.want"
cmp -s "$r/CLAUDE.md" "$work/instr-sep-none.want"
check "remove on a file with no trailing newline restores it with one newline added (documented, accepted loss)" $? \
  "got: $(cat -A "$r/CLAUDE.md" 2>/dev/null)"

echo "instructions: validate before writing"

r=$(new_repo instr-unreadable); mkdir -p "$r/.codegraph"
printf 'keep me\n' > "$r/CLAUDE.md"
chmod 200 "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
chmod 644 "$r/CLAUDE.md" 2>/dev/null
check "unreadable CLAUDE.md: instructions dies instead of overwriting it" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qxF 'keep me' "$r/CLAUDE.md"
check "unreadable CLAUDE.md: original content is not lost" $? "got: $(cat "$r/CLAUDE.md" 2>/dev/null)"
check "unreadable CLAUDE.md: AGENTS.md is not written either (both validated before either is written)" \
  "$([ ! -e "$r/AGENTS.md" ]; echo $?)" "AGENTS.md exists: $(cat "$r/AGENTS.md" 2>/dev/null)"

r=$(new_repo instr-fenced); mkdir -p "$r/.codegraph"
cat > "$r/CLAUDE.md" <<'MARKDOWN'
# Notes

Example of the managed block:

```
<!-- repo-intel:begin -->
fake example, do not touch
<!-- repo-intel:end -->
```

End of notes.
MARKDOWN
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a fenced example block: instructions adds a real block, not fooled by the fenced one" \
  "$(grep -qx 'repo-intel: CLAUDE.md: added' <<<"$out"; echo $?)" "got: $out"
begins=$(grep -cF '<!-- repo-intel:begin -->' "$r/CLAUDE.md")
check "a fenced example block: now has two begin markers total (the example, and the real one)" \
  "$([ "$begins" = 2 ]; echo $?)" "got $begins"
grep -qxF 'fake example, do not touch' "$r/CLAUDE.md"
check "a fenced example block: the example inside the fence is preserved untouched" $? "got: $(cat "$r/CLAUDE.md")"

r=$(new_repo instr-nul); mkdir -p "$r/.codegraph"
printf 'before\x00after\n' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a file with an embedded NUL byte: instructions still adds the block" \
  "$(grep -qx 'repo-intel: CLAUDE.md: added' <<<"$out"; echo $?)" "got: $out"
head -n1 "$r/CLAUDE.md" > "$work/instr-nul-got.bin"
printf 'before\x00after\n' > "$work/instr-nul-want.bin"
cmp -s "$work/instr-nul-got.bin" "$work/instr-nul-want.bin"
check "a file with an embedded NUL byte: the NUL-containing line survives byte for byte" $? \
  "got: $(od -c "$work/instr-nul-got.bin" 2>/dev/null | head -2)"

r=$(new_repo instr-symlink-outside); mkdir -p "$r/.codegraph"
printf 'outside content\n' > "$work/instr-outside-target.md"
ln -s "$work/instr-outside-target.md" "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "CLAUDE.md symlinked outside the repo: instructions dies instead of writing through it" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qxF 'outside content' "$work/instr-outside-target.md"
check "CLAUDE.md symlinked outside the repo: the external target is untouched" $? \
  "got: $(cat "$work/instr-outside-target.md" 2>/dev/null)"

r=$(new_repo instr-symlink-dangling-outside); mkdir -p "$r/.codegraph"
ln -s ../outside-dangling.md "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "CLAUDE.md as a dangling symlink pointing outside the repo: instructions dies" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
check "CLAUDE.md as a dangling symlink pointing outside the repo: nothing gets created at the target" \
  "$([ ! -e "$work/repos/outside-dangling.md" ]; echo $?)" "target was created"

r=$(new_repo instr-dup-begin); mkdir -p "$r/.codegraph"
printf '<!-- repo-intel:begin -->\nA\n<!-- repo-intel:end -->\n<!-- repo-intel:begin -->\nB\n<!-- repo-intel:end -->\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-dup-begin.orig"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "two begin/end pairs outside any fence: instructions dies naming the file" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -q 'CLAUDE.md' <<<"$out"
check "the die message names the file" $? "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-dup-begin.orig"
check "two begin/end pairs: the file is left untouched" $? "got: $(cat "$r/CLAUDE.md")"

r=$(new_repo instr-trailing-ws); mkdir -p "$r/.codegraph"
printf '<!-- repo-intel:begin -->   \n## x\n<!-- repo-intel:end -->\t\n' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1)
check "a marker with trailing spaces/tabs: still recognised, file updated in place not duplicated" \
  "$(grep -qx 'repo-intel: CLAUDE.md: updated' <<<"$out"; echo $?)" "got: $out"
begins=$(grep -cF '<!-- repo-intel:begin -->' "$r/CLAUDE.md")
check "a marker with trailing spaces/tabs: exactly one begin marker after the update" "$([ "$begins" = 1 ]; echo $?)" "got $begins"

r=$(new_repo instr-doctor-invalid); mkdir -p "$r/.codegraph"
printf '<!-- repo-intel:begin -->\nA\n<!-- repo-intel:end -->\n<!-- repo-intel:begin -->\nB\n<!-- repo-intel:end -->\n' > "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" doctor 2>&1); rc=$?
grep -qE '^  instructions +invalid \(' <<<"$out"
check "doctor reports invalid for a malformed block instead of present" $? "got: $out"
check "doctor's exit status is unaffected by a malformed block" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

r=$(new_repo instr-remove-bogus); mkdir -p "$r/.codegraph"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
out=$(cd "$r" && "$cli" instructions --remove --bogus 2>&1); rc=$?
check "instructions --remove --bogus dies on the unknown option" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qF '<!-- repo-intel:begin -->' "$r/CLAUDE.md"
check "instructions --remove --bogus: the block is not removed" $? "got: $(cat "$r/CLAUDE.md" 2>/dev/null)"

echo "instructions: symlink escape (round 2)"

r=$(new_repo instr-escape-absdotdot); mkdir -p "$r/.codegraph"
ln -s "$(realpath "$r")/../instr-escape-absdotdot-outside.md" "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "an absolute dangling symlink target containing .. is refused" "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
check "an absolute dangling symlink target containing ..: nothing gets created at it" \
  "$([ ! -e "$work/repos/instr-escape-absdotdot-outside.md" ]; echo $?)" "target was created"

r=$(new_repo instr-escape-chain); mkdir -p "$r/.codegraph"
ln -s middle.md "$r/CLAUDE.md"
ln -s "$work/instr-escape-chain-missing-external.md" "$r/middle.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "a dangling symlink chain (CLAUDE.md -> middle.md -> missing external file) is refused" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
check "a dangling symlink chain: nothing gets created at the far end, and middle.md itself is untouched" \
  "$([ ! -e "$work/instr-escape-chain-missing-external.md" ] && [ -L "$r/middle.md" ]; echo $?)" \
  "far end exists: $([ -e "$work/instr-escape-chain-missing-external.md" ] && echo yes || echo no); middle.md is a symlink: $([ -L "$r/middle.md" ] && echo yes || echo no)"

r=$(new_repo instr-escape-symlinked-dir); mkdir -p "$r/.codegraph"
printf 'leaked\n' > "$work/instr-escape-symlinked-dir-target.md"
ln -s "$work" "$r/through"
ln -s through/../instr-escape-symlinked-dir-target.md "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "a relative dangling-looking link through a symlinked directory, resolving outside the repo, is refused" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qxF 'leaked' "$work/instr-escape-symlinked-dir-target.md"
check "symlinked-directory escape: the external target is untouched" $? \
  "got: $(cat "$work/instr-escape-symlinked-dir-target.md" 2>/dev/null)"

r=$(new_repo instr-escape-inrepo-still-works); mkdir -p "$r/.codegraph" "$r/sub"
printf 'hi\n' > "$r/sub/real.md"
ln -s sub "$r/through"
ln -s through/../sub/real.md "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "a symlink through a symlinked directory that stays inside the repo still works" \
  "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qF '<!-- repo-intel:begin -->' "$r/sub/real.md"
check "...and the real target actually received the block" $? "got: $(cat "$r/sub/real.md" 2>/dev/null)"

r=$(new_repo instr-escape-doctor-dangling); mkdir -p "$r/.codegraph"
ln -s nonexistent-target.md "$r/CLAUDE.md"
out=$(cd "$r" && "$cli" doctor 2>&1); rc=$?
grep -qE '^  instructions +invalid \(dangling symlink\)$' <<<"$out"
check "doctor reports invalid (dangling symlink) rather than present or missing" $? "got: $out"
check "doctor's exit status is unaffected by a dangling symlink" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

echo "instructions: unterminated code fence"

r=$(new_repo instr-unterminated-fence); mkdir -p "$r/.codegraph"
printf 'Notes\n\n```\nunclosed fence, no closing backticks below\n' > "$r/CLAUDE.md"
cp "$r/CLAUDE.md" "$work/instr-unterminated-fence.orig"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "a file ending inside an open fence: instructions dies instead of appending inside it" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -q 'unterminated code fence' <<<"$out"
check "the die message names the problem" $? "got: $out"
cmp -s "$r/CLAUDE.md" "$work/instr-unterminated-fence.orig"
check "an unterminated fence: the file is left untouched" $? "got: $(cat "$r/CLAUDE.md")"
out=$(cd "$r" && "$cli" doctor 2>&1)
grep -qE '^  instructions +invalid \(' <<<"$out"
check "doctor reports invalid for an unterminated fence" $? "got: $out"

echo "instructions: atomic write"

# A fake `cat` that fails only when asked to read FROM a temp file (matched
# by basename, never by the full path: the test's own $work dir is itself
# under a mktemp'd directory, so a path-wide match would misfire on every
# real file too). This is exactly the shape of the old bug: `cat "$tmp" >
# "$file"` reads the temp to write the real file; a tool that behaves fine on
# every other read but fails on that one specific read is what "a failing
# copy" means here. Real reads (of CLAUDE.md, of the repo's other files)
# still go through to the real cat.
mkdir -p "$work/failcat"
cat > "$work/failcat/cat" <<'FAKECAT'
#!/bin/sh
for a in "$@"; do
  case "$(basename "$a" 2>/dev/null)" in
    tmp.*|.repo-intel-instructions.*) exit 1 ;;
  esac
done
exec /bin/cat "$@"
FAKECAT
chmod +x "$work/failcat/cat"

r=$(new_repo instr-atomic-failure); mkdir -p "$r/.codegraph"
printf 'ORIGINAL CONTENT, MUST SURVIVE A FAILED WRITE\n' > "$r/CLAUDE.md"
out=$(cd "$r" && PATH="$work/failcat:$PATH" "$cli" instructions 2>&1); rc=$?
check "a failing read of the temp file never leaves CLAUDE.md truncated to empty" \
  "$([ -s "$r/CLAUDE.md" ]; echo $?)" "exit code was $rc; output: $out; got $(wc -c < "$r/CLAUDE.md" 2>/dev/null) bytes"
leftover=$(find "$r" -maxdepth 1 -name '.repo-intel-instructions.*' 2>/dev/null)
check "a failing read of the temp file: no stray temp file is left behind" "$([ -z "$leftover" ]; echo $?)" "found: $leftover"

# This one uses an update (a block already present, a second graph appears),
# not an add: that is the path where sed actually copies real content ranges
# into the candidate, rather than just an optional CRLF probe that fails
# open and harmlessly falls back to "no CRLF" without aborting anything.
r=$(new_repo instr-atomic-build-failure); mkdir -p "$r/.codegraph"
printf 'ORIGINAL CONTENT, MUST SURVIVE A FAILED BUILD\n' > "$r/AGENTS.md"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
cp "$r/AGENTS.md" "$work/instr-atomic-build-failure.orig"
mkdir -p "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
mkdir -p "$work/failsed"
cat > "$work/failsed/sed" <<'FAKESED'
#!/bin/sh
exit 1
FAKESED
chmod +x "$work/failsed/sed"
out=$(cd "$r" && PATH="$work/failsed:$PATH" "$cli" instructions 2>&1); rc=$?
check "a failing tool while building the candidate makes instructions exit nonzero" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
cmp -s "$r/AGENTS.md" "$work/instr-atomic-build-failure.orig"
check "a failing tool while building the candidate: the original (pre-update) file is byte-for-byte untouched" $? \
  "got: $(cat "$r/AGENTS.md" 2>/dev/null)"

r=$(new_repo instr-atomic-mode); mkdir -p "$r/.codegraph"
printf 'notes\n' > "$r/AGENTS.md"
chmod 640 "$r/AGENTS.md"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
mode1=$(/bin/ls -l "$r/AGENTS.md" | awk '{print $1}')
mkdir -p "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
mode2=$(/bin/ls -l "$r/AGENTS.md" | awk '{print $1}')
check "file mode (640) is preserved across add" "$([ "$mode1" = "-rw-r-----@" ] || [ "$mode1" = "-rw-r-----" ]; echo $?)" "got: $mode1"
check "file mode (640) is preserved across update" "$([ "$mode2" = "-rw-r-----@" ] || [ "$mode2" = "-rw-r-----" ]; echo $?)" "got: $mode2"

r=$(new_repo instr-atomic-symlink); mkdir -p "$r/.codegraph"
printf 'shared\n' > "$r/AGENTS.md"
ln -s AGENTS.md "$r/CLAUDE.md"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
mkdir -p "$r/graphify-out"; echo '{}' > "$r/graphify-out/graph.json"
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
check "CLAUDE.md stays a symlink after an atomic update through it" "$([ -L "$r/CLAUDE.md" ]; echo $?)" "symlink replaced"
grep -q 'graphify query' "$r/AGENTS.md"
check "...and the update actually landed on the real file" $? "got: $(cat "$r/AGENTS.md" 2>/dev/null)"

echo "instructions: mode seeding, umask, hardlinks"

mkdir -p "$work/failcp"
cat > "$work/failcp/cp" <<'FAKECP'
#!/bin/sh
exit 1
FAKECP
chmod +x "$work/failcp/cp"

r=$(new_repo instr-failcp); mkdir -p "$r/.codegraph"
printf 'ORIGINAL CONTENT, MUST SURVIVE A FAILED MODE COPY\n' > "$r/CLAUDE.md"
chmod 644 "$r/CLAUDE.md"
out=$(cd "$r" && PATH="$work/failcp:$PATH" "$cli" instructions 2>&1); rc=$?
check "a failing cp while seeding the temp file's mode makes instructions exit nonzero" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -qxF 'ORIGINAL CONTENT, MUST SURVIVE A FAILED MODE COPY' "$r/CLAUDE.md"
check "a failing cp while seeding the mode: the original content is untouched" $? \
  "got: $(cat "$r/CLAUDE.md" 2>/dev/null)"
find "$r/CLAUDE.md" -perm 644 | grep -q .
check "a failing cp while seeding the mode: the original mode (644) is untouched, not silently dropped to 600" \
  $? "got: $(/bin/ls -l "$r/CLAUDE.md" 2>/dev/null)"
leftover=$(find "$r" -maxdepth 1 -name '.repo-intel-instructions.*' 2>/dev/null)
check "a failing cp while seeding the mode: no stray temp file is left behind" "$([ -z "$leftover" ]; echo $?)" "found: $leftover"

r=$(new_repo instr-umask-restrictive); mkdir -p "$r/.codegraph"
(cd "$r" && umask 077 && "$cli" instructions >/dev/null 2>&1)
find "$r/CLAUDE.md" -perm 600 | grep -q .
check "a brand new CLAUDE.md respects a restrictive umask (077 -> 600)" $? "got: $(/bin/ls -l "$r/CLAUDE.md" 2>/dev/null)"

r=$(new_repo instr-umask-default); mkdir -p "$r/.codegraph"
(cd "$r" && umask 022 && "$cli" instructions >/dev/null 2>&1)
find "$r/CLAUDE.md" -perm 644 | grep -q .
check "a brand new CLAUDE.md respects the default umask (022 -> 644)" $? "got: $(/bin/ls -l "$r/CLAUDE.md" 2>/dev/null)"

r=$(new_repo instr-umask-group-writable); mkdir -p "$r/.codegraph"
(cd "$r" && umask 002 && "$cli" instructions >/dev/null 2>&1)
find "$r/CLAUDE.md" -perm 664 | grep -q .
check "a brand new CLAUDE.md respects a group-writable umask (002 -> 664)" $? "got: $(/bin/ls -l "$r/CLAUDE.md" 2>/dev/null)"

r=$(new_repo instr-hardlinked); mkdir -p "$r/.codegraph"
printf 'shared content\n' > "$r/CLAUDE.md"
ln "$r/CLAUDE.md" "$r/AGENTS.md"
# A third hardlink outside the repo, as a witness to the ORIGINAL inode: if
# CLAUDE.md got replaced by something that happens to match AGENTS.md (e.g.
# both un-shared the same way), comparing only CLAUDE.md to AGENTS.md
# afterwards would miss that; this witness would not match either.
ln "$r/CLAUDE.md" "$work/instr-hardlinked-witness"
out=$(cd "$r" && "$cli" instructions 2>&1); rc=$?
check "a hardlinked CLAUDE.md/AGENTS.md pair: instructions dies instead of un-sharing them" \
  "$([ "$rc" -ne 0 ]; echo $?)" "exit code was $rc; output: $out"
grep -q 'CLAUDE.md' <<<"$out"
check "the die message names the hardlinked file" $? "got: $out"
grep -qxF 'shared content' "$r/CLAUDE.md" && grep -qxF 'shared content' "$r/AGENTS.md"
check "a hardlinked pair: both files are left with their original content" $? \
  "CLAUDE.md: $(cat "$r/CLAUDE.md" 2>/dev/null); AGENTS.md: $(cat "$r/AGENTS.md" 2>/dev/null)"
find "$r/CLAUDE.md" -samefile "$r/AGENTS.md" | grep -q . && find "$r/CLAUDE.md" -samefile "$work/instr-hardlinked-witness" | grep -q .
check "a hardlinked pair: the inode is still shared (unchanged from before the attempt)" $? \
  "CLAUDE.md and AGENTS.md no longer share an inode, or neither matches the original"

r=$(new_repo instr-hardlinked-doctor); mkdir -p "$r/.codegraph"
printf 'shared\n' > "$r/CLAUDE.md"
ln "$r/CLAUDE.md" "$r/AGENTS.md"
out=$(cd "$r" && "$cli" doctor 2>&1); rc=$?
grep -qE '^  instructions +invalid \(hardlinked file\)$' <<<"$out"
check "doctor reports invalid (hardlinked file) for a hardlinked pair" $? "got: $out"
check "doctor's exit status is unaffected by a hardlinked pair" "$([ "$rc" = 0 ]; echo $?)" "exit code was $rc"

echo "tools"

rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"
r=$(new_repo tools-cfg)
out=$(cd "$r" && "$cli" config --show 2>&1)
check "tools defaults to codegraph,graphify" "$(grep -q ' tools=codegraph,graphify$' <<< "$out"; echo $?)" "got: $out"
(cd "$r" && "$cli" config --global --backend litellm --model m1 >/dev/null 2>&1)
(cd "$r" && "$cli" config --global --tools codegraph >/dev/null 2>&1)
jq -e '. == {"llm":{"backend":"litellm","model":"m1"},"tools":"codegraph"}' "$XDG_CONFIG_HOME/repo-intel/config.json" >/dev/null 2>&1
check "global tools write keeps the llm section" $? "got: $(cat "$XDG_CONFIG_HOME/repo-intel/config.json" 2>/dev/null)"
(cd "$r" && "$cli" config --global --backend ollama >/dev/null 2>&1)
jq -e '. == {"llm":{"backend":"ollama"},"tools":"codegraph"}' "$XDG_CONFIG_HOME/repo-intel/config.json" >/dev/null 2>&1
check "global backend write replaces llm and keeps tools" $? "got: $(cat "$XDG_CONFIG_HOME/repo-intel/config.json" 2>/dev/null)"
cp "$XDG_CONFIG_HOME/repo-intel/config.json" "$work/tools-before.json"
out=$(cd "$r" && "$cli" config --global --tools codgraph 2>&1); rc=$?
check "global config rejects an unknown tools value and writes nothing" \
  "$([ $rc != 0 ] && cmp -s "$work/tools-before.json" "$XDG_CONFIG_HOME/repo-intel/config.json"; echo $?)" "rc=$rc out: $out"
out=$(cd "$r" && "$cli" config --global --model x 2>&1); rc=$?
check "global config --model without --backend is refused" "$([ $rc != 0 ]; echo $?)" "rc=$rc out: $out"
# --global is the remaining write path; an unscoped write is refused before reaching disk.
ro="$work/readonly-config/repo-intel"
mkdir -p "$ro"
printf '{"tools":"both"}\n' > "$ro/config.json"; cp "$ro/config.json" "$work/ro-before.json"
chmod 555 "$ro"
if [ -w "$ro" ]; then
  echo "  skip  directory stays writable (running as root?); skipping the failed-write test"
else
  out=$(XDG_CONFIG_HOME="$work/readonly-config" "$cli" config --global --tools codegraph 2>&1); rc=$?
  check "global config reports a failed write and preserves the previous file" \
    "$([ $rc != 0 ] && grep -qF "could not write $ro/config.json" <<<"$out" && ! grep -q 'wrote' <<<"$out" && cmp -s "$work/ro-before.json" "$ro/config.json"; echo $?)" "rc=$rc out: $out"
fi
chmod 755 "$ro"
profile_options '{"tools":"codegraph","backend":"litellm","model":"m1"}'
out=$(cd "$r" && "$cli" config --show 2>&1)
check "config --show reports profile tools" "$(grep -q ' tools=codegraph$' <<< "$out"; echo $?)" "got: $out"
out=$(cd "$r" && REPO_INTEL_TOOLS=graphify "$cli" config --show 2>&1)
check "REPO_INTEL_TOOLS overrides the profile" "$(grep -q ' tools=graphify$' <<< "$out"; echo $?)" "got: $out"

ru=$(new_repo tools-user)
printf '{"tools":"graphify"}' > "$XDG_CONFIG_HOME/repo-intel/config.json"
for value in absent empty inherit; do
  case "$value" in
    absent) profile_options '{"backend":"litellm"}' ;;
    empty) profile_options '{"backend":"litellm","tools":""}' ;;
    inherit) profile_options '{"backend":"litellm","tools":"inherit"}' ;;
  esac
  out=$(cd "$ru" && "$cli" config --show 2>&1)
  check "profile tools $value falls back to XDG independently of backend" \
    "$(grep -q ' tools=graphify$' <<< "$out" && grep -q 'backend=litellm' <<< "$out"; echo $?)" "got: $out"
done
profile_options '{"tools":"codegraph"}'
out=$(cd "$r" && "$cli" config --show 2>&1)
check "profile tools win over global tools" "$(grep -q ' tools=codegraph$' <<< "$out"; echo $?)" "got: $out"
rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"
profile_options '{"tools":"inherit"}'
out=$(cd "$r" && "$cli" config --show 2>&1)
check "inherit without global tools defaults to codegraph,graphify" "$(grep -q ' tools=codegraph,graphify$' <<< "$out"; echo $?)" "got: $out"

rm -f "$work/graphify.log" "$work/codegraph.log"
profile_options '{"tools":"codegraph"}'
out=$(cd "$r" && "$cli" build 2>&1); rc=$?
check "tools=codegraph: build runs codegraph only and succeeds" \
  "$([ $rc = 0 ] && [ -s "$work/codegraph.log" ] && [ ! -e "$work/graphify.log" ] && [ ! -e "$r/graphify-out" ]; echo $?)" \
  "rc=$rc out: $out; graphify log: $(cat "$work/graphify.log" 2>/dev/null)"

rm -f "$work/graphify.log" "$work/codegraph.log"
profile_options '{"tools":"graphify"}'
out=$(cd "$r" && "$cli" build 2>&1); rc=$?
check "tools=graphify: build runs graphify only and succeeds" \
  "$([ $rc = 0 ] && [ ! -e "$work/codegraph.log" ] && grep -qx 'extract . --code-only' "$work/graphify.log"; echo $?)" \
  "rc=$rc out: $out; codegraph log: $(cat "$work/codegraph.log" 2>/dev/null)"

rm -f "$work/graphify.log" "$work/codegraph.log"
profile_options '{"tools":"graphfy"}'
out=$(cd "$r" && "$cli" build 2>&1); rc=$?
check "an unknown tools value fails the build before running anything" \
  "$([ $rc != 0 ] && grep -q 'tools must be' <<<"$out" && [ ! -e "$work/codegraph.log" ] && [ ! -e "$work/graphify.log" ]; echo $?)" \
  "rc=$rc out: $out"

mkdir -p "$work/bin-nocg"
ln -sf "$work/fakebin/graphify" "$work/bin-nocg/graphify"
ln -sf "$(command -v jq)" "$work/bin-nocg/jq"
profile_options '{"tools":"codegraph"}'
out=$(cd "$r" && PATH="$work/bin-nocg:/usr/bin:/bin" "$cli" build 2>&1); rc=$?
check "tools=codegraph with codegraph missing fails the build instead of doing nothing" \
  "$([ $rc != 0 ] && grep -q 'codegraph missing' <<<"$out"; echo $?)" "rc=$rc out: $out"

mkdir -p "$r/.codegraph" "$r/graphify-out" && printf '{}\n' > "$r/graphify-out/graph.json"
out=$(cd "$r" && PATH="$work/bin-nocg:/usr/bin:/bin" REPO_INTEL_TOOLS=graphify "$cli" doctor 2>&1)
check "doctor: an unused, missing tool is not reported MISSING" \
  "$(grep -qE '^  codegraph +not installed, not used \(tools=graphify\)$' <<<"$out" && ! grep -q MISSING <<<"$out"; echo $?)" "got: $out"
out=$(cd "$r" && "$cli" doctor 2>&1)
check "doctor shows tools and marks the off tool's graph as off" \
  "$(grep -qE '^  tools +codegraph$' <<<"$out" && grep -qE '^  graphify-graph +off \(tools=codegraph\)$' <<<"$out" && grep -qE '^  codegraph-index +present$' <<<"$out"; echo $?)" "got: $out"

(cd "$r" && "$cli" instructions >/dev/null 2>&1)
check "instructions leave the off tool out even when its graph is on disk" \
  "$(grep -q 'use codegraph' "$r/AGENTS.md" && ! grep -q 'use graphify' "$r/AGENTS.md"; echo $?)" "got: $(cat "$r/AGENTS.md" 2>/dev/null)"
check "instructions never tell agents to run the off tool, not even to refresh" \
  "$(grep -q 'Refresh when stale' "$r/AGENTS.md" && ! grep -q 'graphify' "$r/AGENTS.md"; echo $?)" "got: $(cat "$r/AGENTS.md" 2>/dev/null)"
profile_options '{"tools":"graphify"}'
(cd "$r" && "$cli" instructions >/dev/null 2>&1)
check "tools=graphify: the refresh line names only graphify" \
  "$(grep -q 'Refresh when stale.*graphify update' "$r/AGENTS.md" && ! grep -q 'codegraph' "$r/AGENTS.md"; echo $?)" "got: $(cat "$r/AGENTS.md" 2>/dev/null)"

rs=$(new_repo tools-setup)
profile_options '{"tools":"codegraph"}'
rm -f "$work/graphify.log" "$work/codegraph.log"
out=$(cd "$rs" && "$cli" setup 2>&1); rc=$?
check "tools=codegraph: setup skips graphify hooks and its .gitignore entry" \
  "$([ $rc = 0 ] && [ ! -e "$work/graphify.log" ] && grep -qxF '.codegraph/' "$rs/.gitignore" && ! grep -qF 'graphify-out' "$rs/.gitignore"; echo $?)" \
  "rc=$rc out: $out; gitignore: $(cat "$rs/.gitignore" 2>/dev/null); graphify log: $(cat "$work/graphify.log" 2>/dev/null)"

# Turning graphify off after it was set up: its git hooks must not keep rebuilding.
rh=$(new_repo tools-switch)
profile_options '{"tools":"both"}'
(cd "$rh" && "$cli" setup >/dev/null 2>&1)
check "test setup: setup with tools=both installs graphify's post-commit hook" \
  "$(grep -qs graphify-hook-start "$rh/.git/hooks/post-commit"; echo $?)" "hooks: $(ls "$rh/.git/hooks" 2>&1)"
profile_options '{"tools":"codegraph"}'
out=$(cd "$rh" && "$cli" doctor 2>&1)
check "doctor flags graphify hooks left installed after tools turned graphify off" \
  "$(grep -qE '^  graphify-hooks +still installed' <<<"$out"; echo $?)" "got: $out"
rm -f "$work/graphify.log"
out=$(cd "$rh" && "$cli" setup 2>&1); rc=$?
check "setup removes graphify's git hooks once tools turns graphify off" \
  "$([ $rc = 0 ] && grep -qx 'hook uninstall' "$work/graphify.log" && ! grep -qs graphify-hook-start "$rh/.git/hooks/post-commit"; echo $?)" \
  "rc=$rc out: $out; graphify log: $(cat "$work/graphify.log" 2>/dev/null)"
out=$(cd "$rh" && "$cli" doctor 2>&1)
check "doctor is quiet about graphify hooks once they are gone" "$(! grep -q graphify-hooks <<<"$out"; echo $?)" "got: $out"

rm -f "$work/uv.log" "$work/pnpm.log"
out=$(cd "$rs" && PATH=$(install_path bin-uv bin-pnpm fakebin) "$cli" install 2>&1)
check "tools=codegraph: bare install skips graphify" \
  "$([ ! -e "$work/uv.log" ] && grep -qx 'add -g @colbymchenry/codegraph@latest' "$work/pnpm.log"; echo $?)" \
  "uv: $(cat "$work/uv.log" 2>/dev/null); pnpm: $(cat "$work/pnpm.log" 2>/dev/null); out: $out"
rm -f "$work/uv.log"
(cd "$rs" && PATH=$(install_path bin-uv fakebin) "$cli" install graphify >/dev/null 2>&1)
check "naming a tool installs it even when tools turns it off" \
  "$(grep -qxF 'tool install graphifyy[all]@latest' "$work/uv.log" 2>/dev/null; echo $?)" "uv: $(cat "$work/uv.log" 2>/dev/null)"
cfg_reset

echo "tool toggles"

rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"
r=$(new_repo toggles)
show_tools() { (cd "$r" && "$cli" config --show 2>&1 | sed -n 's/.* tools=//p'); }
profile_options '{"codegraph":false,"graphify":false,"codebase_memory":true}'
check "toggles select codebase-memory alone" "$([ "$(show_tools)" = codebase-memory ]; echo $?)" "got: $(show_tools)"
profile_options '{"codebase_memory":true}'
check "an unset toggle takes its default (codegraph and graphify on)" \
  "$([ "$(show_tools)" = codegraph,graphify,codebase-memory ]; echo $?)" "got: $(show_tools)"
profile_options '{"graphify":false}'
check "a saved false turns the tool off instead of reading as unset" "$([ "$(show_tools)" = codegraph ]; echo $?)" "got: $(show_tools)"
profile_options '{"tools":"graphify","codebase_memory":true}'
check "toggles win over the legacy tools value" \
  "$([ "$(show_tools)" = codegraph,graphify,codebase-memory ]; echo $?)" "got: $(show_tools)"
printf '{"tools":"graphify"}\n' > "$XDG_CONFIG_HOME/repo-intel/config.json"
profile_options '{"codegraph":true}'
check "toggles win over the global tools value" "$([ "$(show_tools)" = codegraph,graphify ]; echo $?)" "got: $(show_tools)"
rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"
profile_options '{"codegraph":false,"graphify":false,"codebase_memory":false}'
rm -f "$work/codegraph.log" "$work/graphify.log" "$work/cbm.log"
out=$(cd "$r" && "$cli" build 2>&1); rc=$?
check "every toggle off fails the build before running anything" \
  "$([ $rc != 0 ] && grep -q 'every tool is off' <<<"$out" && [ ! -e "$work/codegraph.log" ] && [ ! -e "$work/graphify.log" ] && ! grep -q '^cli' "$work/cbm.log" 2>/dev/null; echo $?)" "rc=$rc out: $out"
profile_options '{"codegraph":"yes"}'
out=$(cd "$r" && "$cli" config --show 2>&1); rc=$?
check "a toggle that is not true or false is an error" \
  "$([ $rc != 0 ] && grep -q 'option codegraph must be true or false' <<<"$out"; echo $?)" "rc=$rc out: $out"

profile_options '{"codebase_memory":false}'
for case in 'codegraph, codebase-memory-mcp|codegraph,codebase-memory' 'all|codegraph,graphify,codebase-memory,qmd' 'qmd,codegraph|codegraph,qmd' 'graphify both|codegraph,graphify'; do
  v=${case%|*} want=${case#*|}
  got=$(cd "$r" && REPO_INTEL_TOOLS=$v "$cli" config --show 2>&1 | sed -n 's/.* tools=//p')
  check "REPO_INTEL_TOOLS='$v' resolves to $want" "$([ "$got" = "$want" ]; echo $?)" "got: $got"
done
for v in 'codegraph,codgraph' '*' ','; do
  out=$(cd "$r" && REPO_INTEL_TOOLS=$v "$cli" config --show 2>&1); rc=$?
  check "REPO_INTEL_TOOLS='$v' is rejected" "$([ $rc != 0 ] && grep -q 'tools must be' <<<"$out"; echo $?)" "rc=$rc out: $out"
done
(cd "$r" && "$cli" config --global --tools 'codebase-memory-mcp,graphify' >/dev/null 2>&1); rc=$?
check "global --tools stores the canonical list" \
  "$([ $rc = 0 ] && jq -e '.tools == "graphify,codebase-memory"' "$XDG_CONFIG_HOME/repo-intel/config.json" >/dev/null; echo $?)" \
  "rc=$rc got: $(cat "$XDG_CONFIG_HOME/repo-intel/config.json" 2>/dev/null)"
rm -f "$XDG_CONFIG_HOME/repo-intel/config.json"

# Claude reports defaults in inputs; only toggles listed in configured were saved.
mkdir -p "$work/native2/bin" "$work/native2/profile/plugins"
printf '%s\n' '{"plugins":{"repo-intel@kolezka":[{"scope":"user"}]}}' > "$work/native2/profile/plugins/installed_plugins.json"
printf '%s\n' '{"pluginConfigs":{"repo-intel@kolezka":{"options":{"tools":"graphify"}}}}' > "$work/native2/profile/settings.json"
cat > "$work/native2/bin/claude" <<'EOF'
#!/bin/sh
[ "$*" = 'plugin configure repo-intel@kolezka --json' ] || exit 2
jq -n --argjson set "$(cat "$CLAUDE_CONFIG_DIR/configured")" \
  '{inputs:{codegraph:true,graphify:true,codebase_memory:false,backend:"",model:"",base_url:""}, configured:$set}'
EOF
chmod +x "$work/native2/bin/claude"
native2() { (cd "$r" && CLAUDE_CONFIG_DIR="$work/native2/profile" PATH="$work/native2/bin:$PATH" "$cli" config --show 2>&1 | sed -n 's/.* tools=//p'); }
printf '[]' > "$work/native2/profile/configured"
check "installed plugin: unsaved toggle defaults do not hide the legacy tools value" "$([ "$(native2)" = graphify ]; echo $?)" "got: $(native2)"
printf '["codebase_memory"]' > "$work/native2/profile/configured"
check "installed plugin: a saved toggle replaces the legacy tools value" "$([ "$(native2)" = codegraph,graphify ]; echo $?)" "got: $(native2)"

echo "codebase-memory"

rc_repo=$(new_repo cbm); rc_phys=$(cd "$rc_repo" && pwd -P)
profile_options '{"codegraph":false,"graphify":false,"codebase_memory":true}'
rm -f "$work/cbm.log" "$work/cbm.projects" "$work/codegraph.log" "$work/graphify.log"
out=$(cd "$rc_repo" && "$cli" build 2>&1); rc=$?
check "build indexes the repo's physical path with index_repository" \
  "$([ $rc = 0 ] && grep -qxF "cli --quiet index_repository --repo-path $rc_phys" "$work/cbm.log" && grep -q 'codebase-memory: 2 files, 3 nodes, 4 edges' <<<"$out" && [ ! -e "$work/codegraph.log" ] && [ ! -e "$work/graphify.log" ]; echo $?)" \
  "rc=$rc out: $out; log: $(cat "$work/cbm.log" 2>/dev/null)"
printf '3' > "$work/cbm.index-exit"
out=$(cd "$rc_repo" && "$cli" build 2>&1); rc=$?
check "a failing index_repository fails the build" "$([ $rc != 0 ] && grep -q 'index_repository failed (exit 3' <<<"$out"; echo $?)" "rc=$rc out: $out"
rm -f "$work/cbm.index-exit"; printf 'error' > "$work/cbm.index-status"
out=$(cd "$rc_repo" && "$cli" build 2>&1); rc=$?
check "index_repository exiting 0 without status indexed still fails the build" \
  "$([ $rc != 0 ] && grep -q 'status error' <<<"$out"; echo $?)" "rc=$rc out: $out"
rm -f "$work/cbm.index-status"

mkdir -p "$work/bin-nocbm"
ln -sf "$work/fakebin/codegraph" "$work/bin-nocbm/codegraph"; ln -sf "$(command -v jq)" "$work/bin-nocbm/jq"
out=$(cd "$rc_repo" && PATH="$work/bin-nocbm:/usr/bin:/bin" "$cli" build 2>&1); rc=$?
check "codebase-memory alone and missing fails the build" "$([ $rc != 0 ] && grep -q 'codebase-memory-mcp missing' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rc_repo" && PATH="$work/bin-nocbm:/usr/bin:/bin" REPO_INTEL_TOOLS=codegraph,codebase-memory "$cli" build 2>&1); rc=$?
check "codebase-memory missing next to another tool is skipped, not fatal" \
  "$([ $rc = 0 ] && grep -q 'codebase-memory-mcp missing, skipped' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rc_repo" && PATH="$work/bin-nocbm:/usr/bin:/bin" "$cli" setup 2>&1); rc=$?
check "setup with codebase-memory on, missing and no installer stops before changing anything" \
  "$([ $rc != 0 ] && grep -q 'need pnpm or npm to install codebase-memory-mcp' <<<"$out" && [ ! -e "$rc_repo/.gitignore" ]; echo $?)" "rc=$rc out: $out"

out=$(cd "$rc_repo" && "$cli" doctor 2>&1)
check "doctor reports the repo's codebase-memory project" "$(grep -qE "^  codebase-memory +indexed as p-cbm$" <<<"$out"; echo $?)" "got: $out"
check "doctor reports the MCP server as not registered" "$(grep -qE '^  cbm-mcp +not registered for Claude Code' <<<"$out"; echo $?)" "got: $out"
jq -n '{mcpServers: {"codebase-memory-mcp": {command: "codebase-memory-mcp"}}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
out=$(cd "$rc_repo" && "$cli" doctor 2>&1)
check "doctor finds the MCP server in .claude.json" "$(grep -qE "^  cbm-mcp +$CLAUDE_CONFIG_DIR/.claude.json$" <<<"$out"; echo $?)" "got: $out"
rm -f "$CLAUDE_CONFIG_DIR/.claude.json"
jq '. + {enabledPlugins: {"codebase-memory@codebase-memory": true}}' "$CLAUDE_CONFIG_DIR/settings.json" > "$work/s.json" && mv "$work/s.json" "$CLAUDE_CONFIG_DIR/settings.json"
out=$(cd "$rc_repo" && "$cli" doctor 2>&1)
check "doctor finds the MCP server from the codebase-memory plugin" "$(grep -qE '^  cbm-mcp +plugin codebase-memory@codebase-memory$' <<<"$out"; echo $?)" "got: $out"
profile_options '{"codegraph":false,"graphify":false,"codebase_memory":true}'
rcn=$(new_repo cbm-none)
out=$(cd "$rcn" && "$cli" doctor 2>&1)
check "doctor reports a repo codebase-memory never indexed" "$(grep -qE '^  codebase-memory +not indexed \(run: repo-intel build\)$' <<<"$out"; echo $?)" "got: $out"
touch "$work/cbm.list-fail"
out=$(cd "$rc_repo" && "$cli" doctor 2>&1); rc=$?
check "doctor reports a failing codebase-memory CLI as unknown, not as not indexed, and exits nonzero" \
  "$([ $rc != 0 ] && grep -qE '^  codebase-memory +unknown, codebase-memory-mcp cli failed: admission conflict$' <<<"$out"; echo $?)" "rc=$rc got: $out"
out=$(cd "$rc_repo" && "$cli" instructions 2>&1); rc=$?
check "instructions stop when the codebase-memory CLI fails" "$([ $rc != 0 ] && [ ! -e "$rc_repo/AGENTS.md" ]; echo $?)" "rc=$rc out: $out"
rm -f "$work/cbm.list-fail"
out=$(cd "$rc_repo" && REPO_INTEL_TOOLS=graphify "$cli" doctor 2>&1)
check "doctor marks codebase-memory off and skips its CLI" \
  "$(grep -qE '^  codebase-memory +off \(tools=graphify\)$' <<<"$out" && ! grep -q cbm-mcp <<<"$out"; echo $?)" "got: $out"

(cd "$rc_repo" && "$cli" instructions >/dev/null 2>&1); rc=$?
check "instructions describe codebase-memory for an indexed repo" \
  "$([ $rc = 0 ] && grep -q 'use codebase-memory-mcp' "$rc_repo/AGENTS.md" && grep -q 'index_repository --repo-path' "$rc_repo/AGENTS.md" && ! grep -q 'use codegraph\|use graphify\|Refresh when stale' "$rc_repo/AGENTS.md"; echo $?)" \
  "rc=$rc got: $(cat "$rc_repo/AGENTS.md" 2>/dev/null)"
(cd "$rc_repo" && REPO_INTEL_TOOLS=codegraph "$cli" instructions >/dev/null 2>&1)
check "instructions drop codebase-memory once it is off" \
  "$(! grep -q codebase-memory "$rc_repo/AGENTS.md" 2>/dev/null; echo $?)" "got: $(cat "$rc_repo/AGENTS.md" 2>/dev/null)"

mkdir -p "$work/bin-claude" "$work/bin-jq"
ln -sf "$(command -v jq)" "$work/bin-jq/jq"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/claude.log"\n' "$work" > "$work/bin-claude/claude"; chmod +x "$work/bin-claude/claude"
rm -f "$work/pnpm.log" "$work/claude.log" "$work/uv.log"
out=$(cd "$rc_repo" && PATH=$(install_path bin-jq bin-pnpm bin-uv bin-claude) "$cli" install 2>&1); rc=$?
check "bare install with only codebase-memory on installs it and registers the MCP server" \
  "$([ $rc = 0 ] && [ "$(cat "$work/pnpm.log")" = 'add -g codebase-memory-mcp@latest' ] && [ ! -e "$work/uv.log" ] && grep -qx 'mcp add --scope user codebase-memory-mcp -- codebase-memory-mcp' "$work/claude.log"; echo $?)" \
  "rc=$rc out: $out; pnpm: $(cat "$work/pnpm.log" 2>/dev/null); claude: $(cat "$work/claude.log" 2>/dev/null)"
rm -f "$work/pnpm.log" "$work/claude.log"
out=$(cd "$rc_repo" && PATH=$(install_path bin-pnpm bin-claude fakebin) "$cli" install codebase-memory 2>&1); rc=$?
check "install never adds a second codebase-memory-mcp next to one on PATH" \
  "$([ $rc = 0 ] && [ ! -e "$work/pnpm.log" ] && grep -q 'already installed: codebase-memory-mcp 0.0.0-fake' <<<"$out" && [ -s "$work/claude.log" ]; echo $?)" "rc=$rc out: $out"
jq -n '{mcpServers: {"codebase-memory-mcp": {command: "codebase-memory-mcp"}}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
rm -f "$work/claude.log"
out=$(cd "$rc_repo" && PATH=$(install_path bin-claude fakebin) "$cli" install codebase-memory 2>&1); rc=$?
check "install leaves an existing MCP registration alone" \
  "$([ $rc = 0 ] && [ ! -e "$work/claude.log" ] && grep -q 'MCP server already registered' <<<"$out"; echo $?)" "rc=$rc out: $out"
rm -f "$CLAUDE_CONFIG_DIR/.claude.json"
out=$("$cli" install codebase 2>&1); rc=$?
check "install rejects an unknown target" "$([ $rc != 0 ] && grep -q 'unknown target: codebase' <<<"$out"; echo $?)" "rc=$rc out: $out"
cfg_reset

echo "qmd"

rq=$(new_repo qmdrepo); rq_phys=$(cd "$rq" && pwd -P)
mkdir -p "$rq/docs"; printf '# A\n' > "$rq/docs/a.md"; printf '# B\n' > "$rq/README.md"
profile_options '{"codegraph":false,"graphify":false,"qmd":true}'
check "the qmd toggle selects qmd alone" "$([ "$(cd "$rq" && "$cli" config --show 2>&1 | sed -n 's/.* tools=//p')" = qmd ]; echo $?)" ""
rm -f "$work/qmd.log" "$work/codegraph.log" "$work/graphify.log"
out=$(cd "$rq" && "$cli" build 2>&1); rc=$?
check "first build creates the repo's own qmd index with one collection, then updates and embeds" \
  "$([ $rc = 0 ] && grep -qxF "$rq_phys|init" "$work/qmd.log" && grep -qxF "$rq_phys|collection add . --name qmdrepo" "$work/qmd.log" \
     && grep -qxF "$rq_phys|update" "$work/qmd.log" && grep -qxF "$rq_phys|embed" "$work/qmd.log" \
     && grep -q 'qmd: 2 documents indexed and embedded' <<<"$out" && [ ! -e "$work/codegraph.log" ] && [ ! -e "$work/graphify.log" ]; echo $?)" \
  "rc=$rc out: $out; log: $(cat "$work/qmd.log" 2>/dev/null)"
rm -f "$work/qmd.log"
out=$(cd "$rq" && "$cli" build 2>&1); rc=$?
check "a later build keeps the index and its collections" \
  "$([ $rc = 0 ] && ! grep -q '|init$\||collection add' "$work/qmd.log" && grep -qxF "$rq_phys|update" "$work/qmd.log" && [ "$(wc -l < "$rq/.qmd/collections" | tr -d ' ')" = 1 ]; echo $?)" \
  "rc=$rc out: $out; log: $(cat "$work/qmd.log" 2>/dev/null)"
touch "$work/qmd.embed-fail"
out=$(cd "$rq" && "$cli" build 2>&1); rc=$?
check "a failing qmd embed fails the build" "$([ $rc != 0 ] && grep -q 'qmd embed failed' <<<"$out"; echo $?)" "rc=$rc out: $out"
rm -f "$work/qmd.embed-fail"; touch "$work/qmd.embed-noop"
out=$(cd "$rq" && "$cli" build 2>&1); rc=$?
check "qmd embed exiting 0 with documents still unembedded fails the build" \
  "$([ $rc != 0 ] && grep -q 'left 2 documents without vectors' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rq" && "$cli" doctor 2>&1)
check "doctor reports documents still waiting for embeddings" \
  "$(grep -qE '^  qmd-index +2 documents in .qmd/, 2 need embedding \(run: repo-intel build\)$' <<<"$out"; echo $?)" "got: $out"
rm -f "$work/qmd.embed-noop"
(cd "$rq" && "$cli" build >/dev/null 2>&1)
out=$(cd "$rq" && "$cli" doctor 2>&1)
check "doctor reports the repo's qmd index" "$(grep -qE '^  qmd-index +2 documents in .qmd/$' <<<"$out"; echo $?)" "got: $out"
check "doctor reports the qmd MCP server as not registered" "$(grep -qE '^  qmd-mcp +not registered for Claude Code' <<<"$out"; echo $?)" "got: $out"
touch "$work/qmd.foreign"
out=$(cd "$rq" && "$cli" doctor 2>&1); rc=$?
check "doctor refuses a qmd reading from another index and exits nonzero" \
  "$([ $rc != 0 ] && grep -qE "^  qmd-index +unknown, qmd status reports index $work/global/index.sqlite" <<<"$out"; echo $?)" "rc=$rc got: $out"
out=$(cd "$rq" && "$cli" build 2>&1); rc=$?
check "build refuses to update an index that is not the repo's own" \
  "$([ $rc != 0 ] && grep -q "qmd is not using" <<<"$out" && ! grep -q '|update$' <(grep -F "$rq_phys|" "$work/qmd.log" | tail -1); echo $?)" "rc=$rc out: $out"
rm -f "$work/qmd.foreign"
rqd=$(new_repo my.docs); printf '# D\n' > "$rqd/d.md"; rm -f "$work/qmd.log"
out=$(cd "$rqd" && REPO_INTEL_TOOLS=qmd "$cli" build 2>&1); rc=$?
check "a repo name with other characters becomes a clean collection name" \
  "$([ $rc = 0 ] && grep -q '|collection add . --name my-docs$' "$work/qmd.log"; echo $?)" "rc=$rc out: $out"
rqn=$(new_repo qmd-none)
out=$(cd "$rqn" && "$cli" doctor 2>&1)
check "doctor reports a repo without a qmd index" "$(grep -qE '^  qmd-index +none \(run: repo-intel build\)$' <<<"$out"; echo $?)" "got: $out"
out=$(cd "$rq" && REPO_INTEL_TOOLS=codegraph "$cli" doctor 2>&1)
check "doctor marks qmd off and skips its MCP check" \
  "$(grep -qE '^  qmd-index +off \(tools=codegraph\)$' <<<"$out" && ! grep -q qmd-mcp <<<"$out"; echo $?)" "got: $out"

rm -f "$rq/.gitignore"
(cd "$rq" && "$cli" setup >/dev/null 2>&1); rc=$?
check "setup with only qmd on ignores .qmd/ and nothing else" \
  "$([ $rc = 0 ] && [ "$(cat "$rq/.gitignore")" = .qmd/ ]; echo $?)" "rc=$rc got: $(cat "$rq/.gitignore" 2>/dev/null)"
check "instructions describe qmd for a repo with a qmd index" \
  "$(grep -q 'use qmd, from the repo root' "$rq/AGENTS.md" && grep -q 'qmd update && qmd embed' "$rq/AGENTS.md" && ! grep -q 'codebase-memory\|use codegraph\|use graphify' "$rq/AGENTS.md"; echo $?)" \
  "got: $(cat "$rq/AGENTS.md" 2>/dev/null)"
(cd "$rq" && REPO_INTEL_TOOLS=codegraph "$cli" instructions >/dev/null 2>&1)
check "instructions drop qmd once it is off" "$(! grep -q qmd "$rq/AGENTS.md" 2>/dev/null; echo $?)" "got: $(cat "$rq/AGENTS.md" 2>/dev/null)"

out=$(cd "$rq" && PATH="$work/bin-nocbm:/usr/bin:/bin" "$cli" build 2>&1); rc=$?
check "qmd alone and missing fails the build" "$([ $rc != 0 ] && grep -q 'qmd missing' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rq" && PATH="$work/bin-nocbm:/usr/bin:/bin" REPO_INTEL_TOOLS=codegraph,qmd "$cli" build 2>&1); rc=$?
check "qmd missing next to another tool is skipped, not fatal" "$([ $rc = 0 ] && grep -q 'qmd missing, skipped' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rq" && PATH="$work/bin-nocbm:/usr/bin:/bin" REPO_INTEL_TOOLS=qmd "$cli" setup 2>&1); rc=$?
check "setup with qmd on, missing and no installer stops before running anything" "$([ $rc != 0 ] && grep -q 'need pnpm or npm to install qmd' <<<"$out"; echo $?)" "rc=$rc out: $out"

rm -f "$work/pnpm.log" "$work/claude.log"
out=$(cd "$rq" && PATH=$(install_path bin-jq bin-pnpm bin-claude) "$cli" install 2>&1); rc=$?
check "bare install with only qmd on installs it and registers 'qmd mcp'" \
  "$([ $rc = 0 ] && [ "$(cat "$work/pnpm.log")" = 'add -g @tobilu/qmd@latest' ] && grep -qx 'mcp add --scope user qmd -- qmd mcp' "$work/claude.log"; echo $?)" \
  "rc=$rc out: $out; pnpm: $(cat "$work/pnpm.log" 2>/dev/null); claude: $(cat "$work/claude.log" 2>/dev/null)"
rm -f "$work/pnpm.log" "$work/claude.log"
out=$(cd "$rq" && PATH=$(install_path bin-pnpm bin-claude fakebin) "$cli" install qmd 2>&1); rc=$?
check "install never adds a second qmd next to one on PATH" \
  "$([ $rc = 0 ] && [ ! -e "$work/pnpm.log" ] && grep -q 'qmd already installed: qmd 0.0.0-fake' <<<"$out"; echo $?)" "rc=$rc out: $out"
jq -n '{mcpServers: {qmd: {command: "qmd", args: ["mcp"]}}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
rm -f "$work/claude.log"
out=$(cd "$rq" && PATH=$(install_path bin-claude fakebin) "$cli" install qmd 2>&1); rc=$?
check "install leaves an existing qmd MCP registration alone" \
  "$([ $rc = 0 ] && [ ! -e "$work/claude.log" ] && grep -q 'qmd MCP server already registered' <<<"$out"; echo $?)" "rc=$rc out: $out"
out=$(cd "$rq" && "$cli" doctor 2>&1)
check "doctor finds the qmd MCP server in .claude.json" "$(grep -qE "^  qmd-mcp +$CLAUDE_CONFIG_DIR/.claude.json$" <<<"$out"; echo $?)" "got: $out"
jq -n '{mcpServers: {"qmd-notes": {command: "qmd"}}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
out=$(cd "$rq" && "$cli" doctor 2>&1)
check "a server merely named like qmd does not count as the qmd MCP server" "$(grep -qE '^  qmd-mcp +not registered' <<<"$out"; echo $?)" "got: $out"
rm -f "$CLAUDE_CONFIG_DIR/.claude.json"
jq '. + {enabledPlugins: {"qmd@qmd": true}}' "$CLAUDE_CONFIG_DIR/settings.json" > "$work/s.json" && mv "$work/s.json" "$CLAUDE_CONFIG_DIR/settings.json"
out=$(cd "$rq" && "$cli" doctor 2>&1)
check "doctor finds the qmd MCP server from the qmd plugin" "$(grep -qE '^  qmd-mcp +plugin qmd@qmd$' <<<"$out"; echo $?)" "got: $out"
cfg_reset

echo "graphify contract (real binary)"
real_graphify=$(PATH=$orig_path command -v graphify 2>/dev/null || true)
if [ -z "$real_graphify" ]; then
  echo "  skip  real graphify not on PATH; skipping stderr-wording contract test"
else
  # A JS file graphify cannot parse at all; the warning is about the parse, not the language.
  bad=$(new_repo partial-parse-contract)
  printf 'function broken( {\n' > "$bad/broken.js"
  res=$(cd "$bad" && PATH=$orig_path "$real_graphify" extract . --code-only 2>&1 1>/dev/null)
  # Mirrors partial_parse_pattern in bin/repo-intel; catches upstream wording drift.
  grep -Eq '[0-9]+ file\(s\) had syntax errors' <<<"$res"
  check "real graphify's stderr still matches the partial-parse count wording" $? "got: $res"

  # Svelte must stay indexed now that build no longer hides it from graphify.
  sv=$(new_repo svelte-contract)
  printf '<script>\n  export function priceWithTax(p) { return p * 1.23 }\n</script>\n' > "$sv/Price.svelte"
  git -C "$sv" add -A && git -C "$sv" -c user.email=t@t -c user.name=t commit -qm svelte
  (cd "$sv" && PATH=$orig_path "$real_graphify" extract . --code-only >/dev/null 2>&1)
  jq -e '[.nodes[] | tostring | select(test("priceWithTax"))] | length > 0' "$sv/graphify-out/graph.json" >/dev/null 2>&1
  check "real graphify indexes a function defined in a .svelte file" $? \
    "graph: $(head -c 300 "$sv/graphify-out/graph.json" 2>/dev/null)"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
