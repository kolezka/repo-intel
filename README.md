# repo-intel

Claude Code plugin that installs [codegraph](https://www.npmjs.com/package/@colbymchenry/codegraph),
[graphify](https://github.com/safishamsi/graphify) and, optionally,
[codebase-memory-mcp](https://www.npmjs.com/package/codebase-memory-mcp) and
[qmd](https://github.com/tobi/qmd) (local search over the repo's Markdown) in a repository,
keeps the graphs fresh, and routes the agent to the right one. graphify's semantic extraction runs on an
LLM backend you choose (LiteLLM, Ollama, any OpenAI- or Anthropic-compatible endpoint)
instead of Claude Code subagents.

## Install

```text
/plugin marketplace add kolezka/marketplace
/plugin install repo-intel@kolezka
/plugin configure repo-intel@kolezka
/reload-plugins
```

Then, in the repository: `/repo-intel:setup`, or by hand:

```bash
repo-intel doctor
repo-intel setup                         # install, index, .gitignore, graphify git hooks, first build
repo-intel install                       # only the install step: upgrade to latest, graphify as graphifyy[all] via uv/pipx,
                                         # codegraph via pnpm/npm, codebase-memory-mcp and qmd via pnpm/npm
                                         # when they are on, and import this plugin's CLAUDE.md from the global one
repo-intel config --show                 # inspect the effective backend, model, base URL and tools
repo-intel instructions                  # CLAUDE.md/AGENTS.md note so agents without this plugin use the graphs too
repo-intel migrate-hooks                 # dry run: old global hooks this plugin replaces
```

Requirements: `git`, `jq`, and `uv`/`pipx` plus `pnpm`/`npm` for the installs.

### DeepSeek Harness

The `dsh/` adapter imports the published `claude-plugin-dsh` runtime directly. Install
its dependencies with Bun before adding it to a DSH profile:

```bash
cd /abs/path/to/repo-intel/dsh && bun install --frozen-lockfile
dsh plugin --profile <profile> add file:/abs/path/to/repo-intel/dsh
```

Do not rely on `dsh plugin add` to install `claude-plugin-dsh` for you; that has not
been checked. To check what the adapter registers without a DSH profile:

```bash
bun x claude-plugin-dsh@0.2.1 inspect /abs/path/to/repo-intel
```

Do not run the package's `sync` or `scaffold` commands on this adapter: as of `0.2.1` they
write a vendored `claude-compat.js`, which this adapter no longer uses. To move to a newer
runtime, change the exact version in `dsh/package.json`, run `bun install` in `dsh/` to
refresh `dsh/bun.lock`, then run `node --test tests/dsh.test.mjs`.

The adapter registers the repo-intel skills, the routing instructions and the PreToolUse
guard. It does not run the Claude Code SessionStart link hook. `scripts/bump-version.sh`
keeps `dsh/package.json` at the plugin version.

## What the agent gets

Routing lives in [`claude/CLAUDE.md`](claude/CLAUDE.md): codegraph for structure, graphify
for concepts, rg for literal text and complete call-site lists. `repo-intel install` (or
`repo-intel install claude-md` alone) links `${CLAUDE_CONFIG_DIR:-~/.claude}/repo-intel/CLAUDE.md`
to the installed plugin's copy and adds a managed block to
`${CLAUDE_CONFIG_DIR:-~/.claude}/CLAUDE.md` that imports that link with `@<path>`. Re-running
replaces the block in place, backs up the file first, and edits through a symlink. A block
written by an older version, importing a versioned cache path, is rewritten to the link. If
a regular file sits where the link goes, `install` stops and changes nothing.

The link path has no version in it, so the import survives plugin updates. A SessionStart
hook repoints an existing link at the new version; it never creates one. Claude Code loads
memory before SessionStart hooks run, so the first session after an update may still read
the previous version's file (or nothing, if that directory is gone), and the next one reads
the new one. `repo-intel doctor` reports the link (ok, dangling, points elsewhere, or a
regular file) and whether the block imports it.

`repo-intel doctor` also reports a graphify graph as stale when docs changed since the
last `repo-intel build`, committed or not (staged, unstaged and new untracked files
count). graphify's own git hook keeps code current.

Besides that link hook, there is a guard on PreToolUse Skill, Agent and Task. With a backend configured
it denies `/graphify` builds and graphify extraction subagents (also in a repo with no
graph yet) and points to `repo-intel build`. `/graphify query`, `path` and `explain` stay
allowed. Set **Graphify backend** to `agent` in `/plugin configure` to turn the guard off. It costs one `sh` and
one `jq` call for unrelated tools. There are no per-prompt or per-search hooks.

The global import covers your own sessions in every repo. The per-repo block below covers
everyone else. Where both exist, the agent sees the same advice twice, which is harmless.

`repo-intel instructions` writes a short "Code graphs" block into `AGENTS.md`
at the repo root, so an agent without this plugin (Codex, Cursor, a teammate's
Claude Code) still knows to use codegraph and graphify instead of grepping blind.
`CLAUDE.md` gets only an `@AGENTS.md` import, so the note is not repeated; if
`CLAUDE.md` already imports `AGENTS.md` itself, it gets no block at all. Each block
sits between `<!-- repo-intel:begin -->` and `<!-- repo-intel:end -->` markers;
everything else in both files is left alone, and running it again only rewrites a
block if it changed. A `CLAUDE.md` still holding the full note from an older
version gets the import in its place. If the two files are symlinked to each
other, it writes the full note into the shared file once and keeps the symlink.
`repo-intel setup` runs this step automatically after the first build.
`repo-intel instructions --remove` deletes the block (never the file).

Add puts exactly one blank line before the block and `--remove` takes exactly one
out, so the two undo each other. Two cases do not round-trip: a file with no final
newline gets one, and a hand-written blank line right before a hand-written block
is removed with it.

`instructions` writes nothing and exits nonzero on a file it cannot edit safely:
unreadable or unwritable, hardlinked, a dangling symlink, a symlink leaving the
repo, an unterminated code fence, or missing or duplicate markers. Markers inside
code fences are ignored. Writes are atomic and keep the file's mode.

Skills: `/repo-intel:setup`, `/repo-intel:build`, `/repo-intel:route` (which tool answers which question).

## Configure the plugin

In Claude Code, run `/plugin configure repo-intel@kolezka`. If you installed from a different marketplace, use the ID shown in `/plugin`. The options apply to **every repository in this Claude profile**:

| Field | What to enter |
|---|---|
| Use codegraph (`codegraph`) | On by default. Code structure index, no LLM. |
| Use graphify (`graphify`) | On by default. Knowledge graph of code and docs, built on the backend below. |
| Use codebase-memory-mcp (`codebase_memory`) | Off by default. Local code graph served over MCP, no LLM. |
| Use qmd (`qmd`) | Off by default. Local hybrid search (keywords, vectors, reranking) over the repo's Markdown, served over MCP. |
| Graphify backend (`backend`) | A built-in backend or your graphify provider name. Leave blank for the machine-wide backend, or code-only indexing if none is set. |
| Model (`model`) | Optional model name for the selected backend. |
| Base URL (`base_url`) | Optional endpoint for `openai`, `claude`, or `ollama`. Keep API keys in the environment. |

Follow Claude's reload or restart prompt, then run `repo-intel config --show` to see the effective settings. For one command, `REPO_INTEL_TOOLS` overrides the three toggles independently of the backend: a comma list of `codegraph`, `graphify`, `codebase-memory` and `qmd`, or `both` (codegraph and graphify) or `all`. An unknown name is an error, never a silently dropped tool.

Until you save one of the toggles, an older profile's **Graph tools** value (`tools`) and the machine-wide `repo-intel config --global --tools` still apply. Once any toggle is saved, the toggles decide and an unsaved toggle keeps its default. Turning every tool off is an error. Use Claude Code 2.1.285 or later for the native configuration flow, including the CLI's read-only `claude plugin configure --json` lookup.

A tool that is off is skipped everywhere: a bare `install` does not install it
(`install graphify`, `install codegraph`, `install codebase-memory` or `install qmd` still does), `setup` neither installs nor indexes it nor
adds its `.gitignore` entry nor installs its git hooks, `build` does not run it,
`doctor` reports it as off instead of missing, and `instructions` leaves it out of the
note even if its old output is still on disk. Turning graphify off after it was set up
leaves its git hooks rebuilding the graph on every commit: `doctor` reports them, and the
next `setup` removes them with `graphify hook uninstall`, which keeps any other content in
the hook files. When the only tool that is on is missing, the build fails rather than doing nothing.
The build guard hook does not read the tool selection.

### codebase-memory-mcp

`build` runs `codebase-memory-mcp cli index_repository --repo-path <repo>` and fails
unless it exits 0 and reports `status: indexed`. The index lives in the tool's own cache
(`~/.cache/codebase-memory-mcp/`), so `setup` adds nothing to `.gitignore` and no git
hooks for it; rebuild with `repo-intel build`. Next to another tool, a missing
`codebase-memory-mcp` is skipped with a message; alone, it fails the build.

`install` adds `codebase-memory-mcp@latest` with pnpm or npm only when none is on PATH,
because the tool refuses to run two different versions side by side. It then registers
the MCP server for Claude Code with `claude mcp add --scope user codebase-memory-mcp --
codebase-memory-mcp`, unless `~/.claude.json`, the repo's `.mcp.json` or the official
`codebase-memory` plugin already provides it. It never runs the tool's own `install`
command, which also edits agent configs, hooks and your shell profile.

`doctor` shows the repo's project name (`indexed as ...`), `not indexed`, or `unknown`
with the error when the CLI fails, and where the MCP server is registered.

### qmd

qmd indexes the repo's Markdown (`**/*.md`) into a project-local index in `.qmd/`, which
`setup` adds to `.gitignore` (its `index.yml` holds this checkout's absolute path). The
first `build` runs `qmd init` and `qmd collection add . --name <repo folder>`; every
build then runs `qmd update` and `qmd embed` from the repo root. Collections you add
yourself are kept. The build fails if any step fails, if `qmd status` reports an index
other than the repo's own `.qmd/` (for example a parent folder's), or if documents are
left without vectors. The first embed downloads qmd's embedding model (about 300 MB)
into its cache; `qmd query` later also loads its reranking and query-expansion models.

`install` adds `@tobilu/qmd@latest` with pnpm or npm only when no `qmd` is on PATH (it is
often installed with bun) and registers `claude mcp add --scope user qmd -- qmd mcp`,
unless a server named `qmd` or the official `qmd` plugin is already there. Claude Code
starts MCP servers in the project folder, so the one server answers from each repo's own
`.qmd/`. `doctor` shows the number of indexed documents, how many still need
embeddings, and where the MCP server is registered.

### Migrating from `.repo-intel.json`

Open the dialog once in the profile you want to configure. Turn the **Use** toggles on to match the old `tools` value, and `llm.backend`, `llm.model`, `llm.base_url` to **Graphify backend**, **Model**, **Base URL**. If your repos disagree, choose the settings you want for this profile. Nothing imports or deletes the old files; the CLI and hook ignore them. An old unscoped `repo-intel config --backend ...` or `--tools ...` command now reports how to configure the plugin instead of silently changing every repo.

## LLM backend

`repo-intel build` calls `graphify extract --backend <backend> [--model <model>]`.
graphify indexes `.svelte` files itself. Older versions of this plugin added `*.svelte` to
`.graphifyignore`; `doctor` points that line out, and you can delete it.

| Backend | Notes |
|---|---|
| a graphify provider, e.g. `litellm` | Defined with `graphify provider add`; its API key comes from the variable the provider names |
| `ollama` | Local; the build runs one chunk at a time. `--base-url` sets `OLLAMA_HOST` |
| `openai` | With `--base-url` it reaches llama.cpp, vLLM, LM Studio or a LiteLLM proxy |
| `claude` | With `--base-url` it reaches an Anthropic-compatible gateway |
| `gemini`, `deepseek`, `kimi` | graphify's built-in clients |
| `code-only` | No LLM; code structure only. Also what `build` does when nothing is configured |
| `agent` | Build with the current agent CLI: its subagents run `/graphify`, `build` indexes code only |

An explicit `REPO_INTEL_BACKEND` wins over the profile and uses only `REPO_INTEL_MODEL` if supplied. Otherwise the profile's backend, model and URL are selected together. Without a profile backend, `repo-intel` uses the group from `${XDG_CONFIG_HOME:-~/.config}/repo-intel/config.json` if present. `REPO_INTEL_MODEL` can override the model for the selected backend. Only `openai`, `claude` and `ollama` take a base URL here; custom providers keep theirs in `~/.graphify/providers.json`.

To configure the fallback outside Claude, use `repo-intel config --global --backend ollama --model qwen3`. To script the **native profile** configuration instead, Claude Code 2.1.285+ accepts a JSON object of option values on stdin:

```bash
printf '%s\n' '{"backend":"ollama","model":"qwen3","base_url":"http://localhost:11434","tools":"graphify"}' |
  claude plugin configure repo-intel@kolezka --values-stdin
```

codegraph has no LLM step: it indexes with tree-sitter, so there is nothing to route.

`repo-intel build` fails (nonzero) if graphify exits nonzero, or exits 0 but leaves no
valid `graphify-out/graph.json`. It still exits 0 when some files failed to parse,
printing a count; pass `--strict` to fail the build in that case instead.

## Replacing the old global hooks

If `~/.claude/settings.json` already runs `graphify hook-guard` (PreToolUse on every Bash,
Grep, Read and Glob) or `codegraph prompt-hook` (every prompt), both fire next to this
plugin. `repo-intel migrate-hooks --apply` removes exactly those entries (bare, `npx`,
`uvx`, `bunx`, `pnpx` or path forms), keeps a timestamped backup and prints the undo
command. A command that only mentions one of them, or chains something after it, is
yours and stays. The file keeps its permissions.
A symlinked `settings.json` is edited through the link, so a dotfiles setup stays intact.
`hook-guard read` is dropped rather than replaced; the routing note in `claude/CLAUDE.md` covers searches.

## Tests

```bash
bash tests/run.sh
node --test tests/dsh.test.mjs
```

The tests use fake `graphify` and `codegraph` binaries and a temporary `HOME`; they never
touch your real settings or call an LLM. When a real `graphify` is on `PATH`, a few
contract tests also run it on tiny fixtures to catch upstream changes. CI runs both
suites on every pull request and push to `main`.

## Releasing

Version bumps are manual, via GitHub Actions: open the **Actions** tab, pick the
**Release** workflow, click **Run workflow**, and choose `patch`, `minor` or `major`.
The workflow runs the tests, bumps `.claude-plugin/plugin.json`, commits, tags and
pushes, then creates a GitHub release. It only runs on `main`.

If `main` requires pull requests (branch protection), the workflow's push as
`github-actions[bot]` will be rejected. Either add a bypass rule for that actor on
the branch protection ruleset, or swap `GITHUB_TOKEN` for a PAT or GitHub App token
with permission to push directly.
