# Workflow tool

Runs a **dynamic workflow**: a script that orchestrates many subagents in the
background and returns one consolidated result. The tool returns immediately
with `status: "async_launched"`; the final report arrives later as a background
job result message.

Use a workflow when a task needs more agents than one conversation can
coordinate, or when you want the orchestration codified as a script you can
read and rerun: codebase-wide audits, large migrations, cross-checked research,
a plan drafted from several independent angles.

Provide exactly one of:

- `script` — the workflow source, beginning with a literal
  `export const meta = { name, description }` block (an optional `phases`
  array groups agents under named stages in the progress view), followed by
  the body. The body is plain JavaScript with top-level `await`:
  - `agent(prompt, options)` spawns one subagent. Options: `agent` (agent
    identifier), `label`, `schema` (JSON Schema for structured output),
    `schemaMode` (`"permissive"` | `"strict"`), `isolated`, `apply`, `merge`,
    `handle`. A failed or stopped agent call resolves to `null` — use
    `.filter(Boolean)` on fan-out results.
  - `pipeline(items, …stages)` runs one stage function per item in a list.
  - `parallel(thunks)` runs thunks concurrently.
  - `phase(title)` switches the current phase shown in the progress view.
  - `args` is the global holding the `args` input value.
  - `read`/`write`/`display`/`log`/`completion` are available as in eval cells.
  - End with a trailing expression or top-level `return` — that value is the
    workflow's report.
- `name` — a saved workflow (`.tau/workflows/<name>.js` in the project or
  `~/.tau/agent/workflows/`), or a bundled one.
- `scriptPath` — path to a workflow script file on disk. Every run persists its
  script and returns the path, so you can edit that file and re-invoke with the
  same `scriptPath` to iterate.

Optional:

- `args` — any JSON value exposed to the script as the global `args`
  (a research question, a list of target paths, a config object).
- `resumeFromRunId` — the `runId` of a prior run in this session. Completed
  `agent()` calls with unchanged inputs replay from cache; the rest run live.
  Same session only.

Subagents spawned by the workflow run with the same permission model as `task`
tool subagents. Shell commands, web fetches, and other tools that require
approval can still prompt mid-run.

Limits: up to 16 concurrent agents, 1000 agents per run. A workflow that fans
work out across many small agents preserves more progress when stopped than one
long agent.
