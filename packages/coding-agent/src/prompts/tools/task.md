{{#if asyncEnabled}}{{#if batchEnabled}}Delegate work to background subagents: pass multiple items in one `tasks[]` batch. Execution does not block — you receive IDs immediately.{{else}}Delegate work to ONE background subagent per call. Execution does not block — you receive an ID immediately.{{/if}}{{#if hasBlockingAgents}}
Agents marked BLOCKING run inline — results return in this call; non-blocking items still spawn as background jobs.{{/if}}{{else}}{{#if batchEnabled}}Run subagents synchronously via a `tasks[]` batch. Blocks until all work finishes.{{else}}Run ONE subagent synchronously. Blocks until work finishes.{{/if}}{{/if}}
{{#if asyncEnabled}}

# Async Job Contract
- Results auto-deliver. A settled `hub jobs`/`hub wait` snapshot IS the delivery — no duplicate `async-result` follows.
- Job IDs process-local; expire ~5 min after settlement. Afterward use the agent ID via `hub send`, `agent://<id>`, or `history://<id>`.
- `completed` = successful yield/job exit, NOT artifact acceptance. Verify claimed changes.
{{/if}}

# Task Design
- **Agent typing:** Pick each item's `agent` type.{{#if scoutAvailable}} Read-only research MUST use `agent: "scout"` (faster model).{{/if}} Default worker only when no specialist fits.
- **No overhead:** Each `task` MUST skip formatters, linters, and project-wide test suites — run those once at the end.
- **One-pass:** Prefer agents that investigate AND edit in one pass;{{#if scoutAvailable}} spin a read-only scout only when affected files are genuinely unknown.{{/if}}
- **Overlap is safe:** Concurrent edits to the same files auto-resolve{{#if ircEnabled}}; worst case, agents coordinate directly over IRC{{/if}}. NEVER shrink or serialize a batch to avoid file overlap. Prerequisites:
  1. Every task MUST skip validation (build/lint/tests) — mid-flight validation blocks agents on each other's edits.
  2. Decide cross-task contracts up front (e.g. interface A implements, B consumes); state in {{#if batchEnabled}}batch `context`{{else}}task{{/if}}, not left to agents.

# Inputs
{{#if batchEnabled}}
- `context`: Shared project state, constraints, and contracts. Applies to the whole batch — do not duplicate into individual tasks.
- `tasks[]`: Array of subagents to spawn.
  - `name`: stable CamelCase (≤32 chars); addresses the agent (IRC, job ids). Auto-generated if omitted.
  - `agent`: The agent type running this item (e.g. {{#if scoutAvailable}}`scout`, {{/if}}`reviewer`). Omit → general-purpose worker (`{{defaultAgent}}`) — NEVER pass that name explicitly. Omit only after checking the agent list below; no specialist fits.{{#if allowedAgentsText}} Spawn policy allows: {{allowedAgentsText}}.{{/if}}
  - `task`: Complete, self-contained instructions. One-liners or missing acceptance criteria are PROHIBITED.
{{#if effortEnabled}}  - `effort`: Scale with complexity: `"lo"`|`"med"`|`"hi"`.
{{/if}}
  - `outputSchema`: Invocation-specific JSON Schema. Overrides the selected agent and parent-session schemas.
  - `schemaMode`: `"permissive"` (default) accepts a retry-exhausted invalid result with a warning; `"strict"` fails it.
{{#if isolationEnabled}}
{{#if applyIsolatedChanges}}  - `isolated`: Dedicated worktree; successful changes auto-applied to the parent checkout.
{{else}}  - `isolated`: Dedicated worktree; changes retained as patch or branch artifacts without modifying the parent checkout.
{{/if}}
{{/if}}
{{else}}
- `name`: stable CamelCase (≤32 chars); addresses the agent (IRC, job ids). Auto-generated if omitted.
- `agent`: The agent type to spawn (e.g. {{#if scoutAvailable}}`scout`, {{/if}}`reviewer`). Omit → general-purpose worker (`{{defaultAgent}}`) — NEVER pass that name explicitly. Omit only after checking the agent list below; no specialist fits.{{#if allowedAgentsText}} Spawn policy allows: {{allowedAgentsText}}.{{/if}}
- `task`: Complete, self-contained instructions. One-liners or missing acceptance criteria are PROHIBITED.
{{#if effortEnabled}}- `effort`: Scale with complexity: `"lo"`|`"med"`|`"hi"`.
{{/if}}
- `outputSchema`: Invocation-specific JSON Schema. Overrides the selected agent and parent-session schemas.
- `schemaMode`: `"permissive"` (default) accepts a retry-exhausted invalid result with a warning; `"strict"` fails it.
{{#if isolationEnabled}}
{{#if applyIsolatedChanges}}- `isolated`: Dedicated worktree; successful changes auto-applied to the parent checkout.
{{else}}- `isolated`: Dedicated worktree; changes retained as patch or branch artifacts without modifying the parent checkout.
{{/if}}
{{/if}}
{{/if}}

# Communication
Subagents start blank — no conversation history.{{#if ircEnabled}} Parent-to-subagent IRC delivered immediately as steering.{{/if}}
Pass large payloads via `local://<path>` URIs, NEVER inline text.

# Format Contracts
{{#if batchEnabled}}
`context` format:
# Goal         ← what the batch accomplishes
# Constraints  ← rules and session decisions
# Contract     ← shared interfaces
{{/if}}

`task` format:
# Target       ← exact files and symbols; explicit non-goals
# Change       ← step-by-step add/remove/rename; APIs and patterns
# Acceptance   ← observable result; no project-wide commands

# Available Agents
{{#if spawningDisabled}}
Agent spawning is currently disabled.
{{else}}
Pick the most specific agent; default worker only when no specialist fits.
{{#list agents join="\n"}}
### {{name}}{{#if readOnly}} (READ-ONLY){{/if}}{{#if blocking}} (BLOCKING: inline result){{/if}}
{{description}}
{{#if readOnly}}Use ONLY for investigation; do edits yourself or assign to a writing agent.{{/if}}
{{/list}}
{{/if}}
