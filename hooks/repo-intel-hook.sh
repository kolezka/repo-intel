#!/bin/sh
# repo-intel build guard: with a non-agent backend configured, deny graphify builds
# that would run on agent subagents. Routing advice lives in claude/CLAUDE.md, not here.
# Usage: repo-intel-hook.sh pre-llm  (PreToolUse hook JSON on stdin)

[ "$1" = pre-llm ] || exit 0
input=$(cat)

# jq is the only hard dependency; without it, stay out of the way.
command -v jq >/dev/null 2>&1 || exit 0

# One jq call for every field. Fields are joined with the ASCII unit separator (a
# non-whitespace IFS keeps empty fields); newlines become ";" so the prompt stays on one line.
fields=$(printf '%s' "$input" | jq -r '[
  .tool_name, .tool_input.skill, .tool_input.args, .tool_input.prompt
] | map((. // "") | tostring | gsub("[\r\n]"; ";") | gsub("\u001f"; " ")) | join("\u001f")' 2>/dev/null) || exit 0

us=$(printf '\037')
IFS=$us read -r tool_name skill_name skill_args agent_prompt <<EOF
$fields
EOF

# Cheap exits first: most Skill and Agent calls have nothing to do with graphify.
case $tool_name in
Skill)
  case $skill_name in
  graphify|*:graphify) ;;
  *) exit 0 ;;
  esac
  case $(printf '%s' "$skill_args" | awk '{print $1}') in
  query|path|explain) exit 0 ;;
  esac
  ;;
Agent|Task)
  # Match the extraction spec's opening line only, so prompts that merely quote it pass.
  printf '%s' "$agent_prompt" | grep -Eq '^[[:space:]]*You are a graphify extraction subagent' || exit 0
  ;;
*) exit 0 ;;
esac

# Profile options come natively from Claude (/plugin configure), the same values the
# CLI reads. The shared helper applies the same precedence; no repository file is read.
. "$(dirname "$0")/../lib/repo-intel-config.sh" 2>/dev/null || exit 0
RI_P_TOOLS=${CLAUDE_PLUGIN_OPTION_TOOLS:-} RI_P_BACKEND=${CLAUDE_PLUGIN_OPTION_BACKEND:-}
RI_P_MODEL=${CLAUDE_PLUGIN_OPTION_MODEL:-} RI_P_BASE_URL=${CLAUDE_PLUGIN_OPTION_BASE_URL:-}
RI_P_SRC="plugin options"
note=""
# An invalid value still names a non-agent backend; deny and say why rather than let subagents run.
ri_resolve_llm || note=" Config problem: $RI_ERR."
backend=$RI_BACKEND; model=$RI_MODEL
[ -n "$backend" ] && [ "$backend" != agent ] || exit 0

reason="repo-intel: graphify semantic extraction here runs on the ${backend}${model:+/$model} backend, not on agent subagents. Run \`repo-intel build\` (Bash) instead. Graph reads stay allowed: \`graphify query|path|explain\`. To build with subagents on purpose, the user can set backend to agent with \`/plugin configure\` (plugin repo-intel).${note}"
jq -cn --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
exit 0
