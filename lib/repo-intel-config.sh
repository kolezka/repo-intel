# repo-intel config precedence, shared by bin/repo-intel (bash) and the build guard hook (sh).
# POSIX sh, needs jq. Callers set the profile options first (RI_P_TOOLS, RI_P_BACKEND,
# RI_P_MODEL, RI_P_BASE_URL, RI_P_SRC), each possibly empty. Nothing here reads or
# writes a repository file.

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

# Sets RI_TOOLS and RI_TOOLS_SRC independently of the LLM group: REPO_INTEL_TOOLS, else
# the profile unless it is empty or "inherit", else the --global store, else both.
# An unknown value is an error so a typo never silently turns a tool off.
ri_resolve_tools() {
  RI_ERR='' RI_TOOLS='' RI_TOOLS_SRC=''
  if [ -n "${REPO_INTEL_TOOLS:-}" ]; then
    RI_TOOLS=$REPO_INTEL_TOOLS RI_TOOLS_SRC=REPO_INTEL_TOOLS
  elif [ -n "${RI_P_TOOLS:-}" ] && [ "$RI_P_TOOLS" != inherit ]; then
    RI_TOOLS=$RI_P_TOOLS RI_TOOLS_SRC=${RI_P_SRC:-plugin options}
  else
    ri_read_global || return 1
    if [ -n "$RI_G_TOOLS" ]; then RI_TOOLS=$RI_G_TOOLS RI_TOOLS_SRC=$(ri_global_file)
    else RI_TOOLS=both RI_TOOLS_SRC=default; fi
  fi
  case $RI_TOOLS in
    codegraph|graphify|both) return 0 ;;
  esac
  RI_ERR="tools must be codegraph, graphify or both (got \"$RI_TOOLS\" from $RI_TOOLS_SRC)"
  return 1
}
