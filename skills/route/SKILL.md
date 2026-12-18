---
name: route
description: Use when deciding how to answer a question about a repository that has a .codegraph/ index, a graphify-out/graph.json graph, a codebase-memory-mcp project or a .qmd/ index, such as where something is defined, who calls it, what breaks if it changes, how a feature works, or why a design was chosen.
---

# Choosing codegraph, graphify, codebase-memory-mcp, qmd or rg

Use only the tools `repo-intel config --show` lists in `tools=`.

| Question | Tool |
|---|---|
| Where is X defined, who calls X, what does X call | codegraph: `codegraph_explore` MCP tool, or `codegraph explore "<symbols>"` |
| What breaks if X changes, which tests cover it | `codegraph impact X`, `codegraph affected <files>` |
| How does a feature work end to end | codegraph first; graphify for the docs and decisions around it |
| Concepts, architecture, why something was decided | `graphify query "<question>"`, `graphify explain X` |
| How two things connect | `graphify path "A" "B"` |
| Symbol search, call paths, architecture summary, impact of uncommitted changes (codebase-memory on) | codebase-memory-mcp MCP tools: `search_graph`, `trace_path`, `get_architecture`, `detect_changes`, `get_code_snippet` |
| Which Markdown doc or note covers a topic (qmd on) | qmd MCP tools `query`, `get`, `multi_get`, or `qmd query "<question>"` from the repo root |
| Literal text, config values, error strings | `rg` |
| Every call site before calling a change safe | `rg`, after the graph pointed you to the area |

Rules:

- One graph call replaces a round of grep and file reads. Start there for broad
  questions, then read only the files it names.
- The graphs miss things: dynamic dispatch, generated code, bodies wrapped in
  higher-order calls. A claim that something is unused or safe to change needs `rg`.
- Stale graph (`repo-intel doctor` says so): run `repo-intel build` before
  relying on it.
