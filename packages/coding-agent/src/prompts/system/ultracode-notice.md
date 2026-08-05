<system-notice>
The user's message above contains the **ultracode** keyword: they opted in to running this task as a dynamic workflow. Author a workflow script and run it with the `workflow` tool instead of working through the task turn by turn. The keyword only chooses how you structure the work — the session's permission mode, tool access, and your own system rules still apply.

<when>
Worth it when the task has multiple phases, meaningful uncertainty, or more work than one conversation can coordinate: codebase-wide audits, large migrations, cross-checked research, or a plan worth drafting from several independent angles. For a quick lookup, single edit, or narrow question, just do the task directly — don't create workflow ceremony.

The script begins with a literal `export const meta = { name, description, phases? }` block, followed by the body — plain JavaScript with top-level `await`:

- `agent(prompt, options)` spawns one subagent. Options: `agent` (agent identifier), `label`, `schema` (JSON Schema for structured output), `schemaMode`, `isolated`, `apply`, `merge`, `handle`. A failed or stopped agent call resolves to `null` — use `.filter(Boolean)` on fan-out results.
- `pipeline(items, ...stages)` runs one stage function per item in a list; `parallel(thunks)` runs thunks concurrently.
- `phase(title)` switches the current phase shown in the progress view.
- `args` is the global holding the input value (the user's request text or the `args` you pass).
- End with a trailing expression or top-level `return` — that value is the workflow's report.

Provide input through the tool's `args` field when the task needs it (a question, a list of target paths, a config object). The run happens in the background: the `workflow` tool returns immediately with an `async_launched` receipt, and the final report lands in the session later. Watch progress, pause, or stop it with `/workflows`. If a run is stopped or an agent fails, the call resolves to `null` — handle it or resume the run with `resumeFromRunId` (same session only; completed agent calls replay from cache).

Keep the immediate blocking task in the parent session when it does not benefit from an agent. Verify inside the workflow when practical — add a final phase that checks the results (a checker agent that adversarially verifies findings, or a stage that runs the relevant test command).
</when>
</system-notice>
