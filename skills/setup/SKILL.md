---
name: setup
description: Use when the user asks to set up, install, enable or configure codegraph, graphify, codebase-memory-mcp or qmd in a repository, to choose which of them a repo uses, to choose the LLM backend (LiteLLM, Ollama, OpenAI-compatible, Claude, Gemini, or the current agent CLI) that builds the graphify graph, or to remove the old global graphify/codegraph hooks this plugin replaces.
---

# repo-intel setup

The CLI is `repo-intel` (on PATH while the plugin is enabled; otherwise
`${CLAUDE_PLUGIN_ROOT}/bin/repo-intel`). Run every step from the repository root.

1. `repo-intel doctor`. Read the report, then act only on what it lists. Its
   `tools` line says which tools the repo uses. To change them, direct the user
   to the **Use codegraph**, **Use graphify**, **Use codebase-memory-mcp** and
   **Use qmd** toggles in `/plugin configure repo-intel@kolezka`. The choice applies to every
   repo using that Claude profile. For one run only, use for example
   `REPO_INTEL_TOOLS=codegraph,codebase-memory`. A tool marked "off" is not missing.
2. `repo-intel setup`. One command, no separate install step: it installs or
   upgrades every tool the `tools` line turns on (graphify always as the newest
   `graphifyy[all]` via uv or pipx, codegraph at its latest via pnpm or npm,
   codebase-memory-mcp and qmd via pnpm or npm when not on PATH yet), registers
   the codebase-memory-mcp and qmd MCP servers for Claude Code (the user restarts
   Claude to load them), imports this plugin's routing note into the global
   `CLAUDE.md`, indexes codegraph, adds `.codegraph/` and `graphify-out/cache/`
   to `.gitignore`, installs graphify's git hooks, runs the first build, then
   writes a short "Code graphs" block into `AGENTS.md` (imported from `CLAUDE.md`
   with `@AGENTS.md`, not repeated there) so an agent without this plugin still
   uses the graphs. The user can remove that block later with
   `repo-intel instructions --remove`; it never deletes either file. With qmd on,
   tell the user the first build downloads an embedding model of about 300 MB.
   Missing `jq`: tell the user, since the build guard hook stays off without it.
3. Setup failed: report its output. "not on PATH after installing it" means the
   installer's bin directory is missing from PATH; for uv, `uv tool update-shell`
   fixes it, then rerun setup. A regular file at the claude-md link path: ask the
   user before moving that file away, then rerun setup.
4. Backend unset: setup still succeeds and graphify indexes code only. Tell the
   user, and offer the providers from `graphify provider list`, `ollama` for a
   local model, `agent` to build with the current agent CLI (its subagents run
   `/graphify`; `repo-intel build` then indexes code only), or keeping code-only.
   They enter the backend and optional model or base URL in
   `/plugin configure repo-intel@kolezka` (use the actual marketplace ID if
   installed elsewhere), follow Claude's reload or restart prompt, then
   `repo-intel build` picks it up. API keys stay in the environment.
5. `doctor` reported duplicate global hooks: show `repo-intel migrate-hooks`
   (a dry run), ask, then run `repo-intel migrate-hooks --apply`. It backs up
   `settings.json` first and prints the undo command.

Report what changed, the backend in use, and anything that failed, with its output.
