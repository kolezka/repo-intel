# repo-intel config precedence, shared by bin/repo-intel (bash) and the build guard hook (sh).
# POSIX sh, needs jq. Callers set the profile options first (RI_P_BACKEND, RI_P_MODEL,
# RI_P_BASE_URL, RI_P_SRC; for tools RI_P_CODEGRAPH, RI_P_GRAPHIFY, RI_P_CODEBASE_MEMORY,
# RI_P_QMD, each "true", "false" or "" when unset, and the legacy RI_P_TOOLS), each possibly empty.
# Nothing here reads or writes a repository file.

ri_us=$(printf '\037')
ri_global_file() { printf '%s/repo-intel/config.json' "${XDG_CONFIG_HOME:-$HOME/.config}"; }

# Lazily loads the machine-wide (--global) store into RI_G_*. Returns 1 with RI_ERR
# set if it exists but is not a JSON object.
ri_read_global() {
  [ "${ri_g_loaded:-0}" = 1 ] && return 0
  RI_G_BACKEND='' RI_G_MODEL='' RI_G_BASE_URL='' RI_G_TOOLS=''
  ri_f=$(ri_global_file)
  if [ -f "$ri_f" ]; then
    ri_row=$(jq -r 'if type == "object" then [.llm.backend, .llm.model, .llm.base_url, .tools]
      | map((. // "") | tostring | gsub("[\r\n\u001f]"; " ")) | join("\u001f")
      else error("not an object") end' "$ri_f" 2>/dev/null) || { RI_ERR="$ri_f is not valid JSON"; return 1; }
    IFS=$ri_us read -r RI_G_BACKEND RI_G_MODEL RI_G_BASE_URL RI_G_TOOLS <<EOF
$ri_row
EOF
  fi
  ri_g_loaded=1
}

# Sets RI_BACKEND, RI_MODEL, RI_BASE_URL and RI_LLM_SRC from exactly one group:
# REPO_INTEL_BACKEND (with REPO_INTEL_MODEL, no URL), else the profile, else the
# --global store. REPO_INTEL_MODEL also overrides the model of the selected group.
ri_resolve_llm() {
  RI_ERR='' RI_BACKEND='' RI_MODEL='' RI_BASE_URL='' RI_LLM_SRC=''
  if [ -n "${REPO_INTEL_BACKEND:-}" ]; then
    RI_BACKEND=$REPO_INTEL_BACKEND RI_MODEL=${REPO_INTEL_MODEL:-} RI_LLM_SRC=REPO_INTEL_BACKEND
    return 0
  fi
  if [ -n "${RI_P_BACKEND:-}" ]; then
    RI_BACKEND=$RI_P_BACKEND RI_MODEL=${REPO_INTEL_MODEL:-${RI_P_MODEL:-}} RI_BASE_URL=${RI_P_BASE_URL:-}
    RI_LLM_SRC=${RI_P_SRC:-plugin options}
    # The form cannot enforce this, so check it here, before anything runs.
    if [ -n "$RI_BASE_URL" ]; then
      case $RI_BACKEND in
        openai|claude|ollama) ;;
        *) RI_ERR="base_url only applies to openai, claude and ollama (backend \"$RI_BACKEND\" from $RI_LLM_SRC); a graphify provider keeps its URL in ~/.graphify/providers.json. Fix it with /plugin configure"; return 1 ;;
      esac
    fi
    return 0
  fi
  ri_read_global || return 1
  if [ -n "$RI_G_BACKEND" ]; then
    RI_BACKEND=$RI_G_BACKEND RI_MODEL=${REPO_INTEL_MODEL:-$RI_G_MODEL} RI_BASE_URL=$RI_G_BASE_URL
    RI_LLM_SRC=$(ri_global_file)
  fi
  return 0
}

# Canonical tool names, in the order a tools list is printed.
ri_tools_help='a comma list of codegraph, graphify, codebase-memory and qmd (or both, all)'

# Joins the ri_cg/ri_gf/ri_cm/ri_qm flags into RI_TOOLS and RI_USE_*. Returns 1 if all are off.
ri_set_tools() {
  RI_USE_CODEGRAPH=$ri_cg RI_USE_GRAPHIFY=$ri_gf RI_USE_CODEBASE_MEMORY=$ri_cm RI_USE_QMD=$ri_qm RI_TOOLS=''
  [ "$ri_cg" = 1 ] && RI_TOOLS=codegraph
  [ "$ri_gf" = 1 ] && RI_TOOLS=${RI_TOOLS:+$RI_TOOLS,}graphify
  [ "$ri_cm" = 1 ] && RI_TOOLS=${RI_TOOLS:+$RI_TOOLS,}codebase-memory
  [ "$ri_qm" = 1 ] && RI_TOOLS=${RI_TOOLS:+$RI_TOOLS,}qmd
  [ -n "$RI_TOOLS" ]
}

# Parses a tools value: names separated by commas or spaces, "both" (codegraph and
# graphify) or "all". codebase-memory-mcp is accepted for codebase-memory. Returns 1 on
# an unknown name or an empty list, so a typo never silently turns a tool off.
ri_parse_tools() {
  ri_cg=0 ri_gf=0 ri_cm=0 ri_qm=0
  # Only these characters, so the unquoted loop below can never glob.
  case $1 in *[!a-z,\ -]*|'') return 1 ;; esac
  for ri_t in $(printf '%s' "$1" | tr ',' ' '); do
    case $ri_t in
      codegraph) ri_cg=1 ;;
      graphify) ri_gf=1 ;;
      codebase-memory|codebase-memory-mcp) ri_cm=1 ;;
      qmd) ri_qm=1 ;;
      both) ri_cg=1 ri_gf=1 ;;
      all) ri_cg=1 ri_gf=1 ri_cm=1 ri_qm=1 ;;
      *) return 1 ;;
    esac
  done
  ri_set_tools
}

# Sets RI_TOOLS (canonical list), RI_USE_CODEGRAPH, RI_USE_GRAPHIFY, RI_USE_CODEBASE_MEMORY,
# RI_USE_QMD and RI_TOOLS_SRC, independently of the LLM group. First match wins: REPO_INTEL_TOOLS,
# the profile toggles if any is set (an unset one takes its default: codegraph and
# graphify on, codebase-memory and qmd off), the legacy profile tools value unless empty or
# "inherit", the --global store, else codegraph and graphify.
ri_resolve_tools() {
  RI_ERR='' RI_TOOLS='' RI_TOOLS_SRC=''
  if [ -n "${REPO_INTEL_TOOLS:-}" ]; then
    RI_TOOLS_SRC=REPO_INTEL_TOOLS
    ri_parse_tools "$REPO_INTEL_TOOLS" && return 0
    RI_ERR="tools must be $ri_tools_help (got \"$REPO_INTEL_TOOLS\" from $RI_TOOLS_SRC)"; return 1
  fi
  if [ -n "${RI_P_CODEGRAPH:-}${RI_P_GRAPHIFY:-}${RI_P_CODEBASE_MEMORY:-}${RI_P_QMD:-}" ]; then
    RI_TOOLS_SRC=${RI_P_SRC:-plugin options}
    ri_cg=1 ri_gf=1 ri_cm=0 ri_qm=0
    for ri_kv in "codegraph=${RI_P_CODEGRAPH:-}" "graphify=${RI_P_GRAPHIFY:-}" "codebase_memory=${RI_P_CODEBASE_MEMORY:-}" "qmd=${RI_P_QMD:-}"; do
      ri_v=${ri_kv#*=}
      case $ri_v in
        true) ri_b=1 ;;
        false) ri_b=0 ;;
        '') continue ;;
        *) RI_ERR="option ${ri_kv%%=*} must be true or false (got \"$ri_v\" from $RI_TOOLS_SRC)"; return 1 ;;
      esac
      case ${ri_kv%%=*} in
        codegraph) ri_cg=$ri_b ;;
        graphify) ri_gf=$ri_b ;;
        codebase_memory) ri_cm=$ri_b ;;
        qmd) ri_qm=$ri_b ;;
      esac
    done
    ri_set_tools && return 0
    RI_ERR="every tool is off in $RI_TOOLS_SRC; turn at least one on with /plugin configure"; return 1
  fi
  if [ -n "${RI_P_TOOLS:-}" ] && [ "$RI_P_TOOLS" != inherit ]; then
    ri_tools_value=$RI_P_TOOLS RI_TOOLS_SRC="${RI_P_SRC:-plugin options}, legacy tools"
  else
    ri_read_global || return 1
    if [ -n "$RI_G_TOOLS" ]; then ri_tools_value=$RI_G_TOOLS RI_TOOLS_SRC=$(ri_global_file)
    else ri_tools_value=both RI_TOOLS_SRC=default; fi
  fi
  ri_parse_tools "$ri_tools_value" && return 0
  RI_ERR="tools must be $ri_tools_help (got \"$ri_tools_value\" from $RI_TOOLS_SRC)"
  return 1
}
