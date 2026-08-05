Agent coordination: peer messaging, background-job control, supervised long-running processes. Main agent is `Main`; subagents inherit task ID.
Use `op: "list"` to discover peers. Address peers by exact roster ID — NEVER invent names.

# Messaging & Jobs

Background jobs auto-deliver — NEVER poll; a settled `jobs`/`wait` snapshot IS the delivery and suppresses duplicate `async-result`.

- **`send`** (with `to`): fire-and-forget, NEVER blocks. Delivery receipts immediate; `failed` → peer gone, don't retry.
  Wakes `idle`/`parked` peers. Answering: lead with answer, NEVER quote, set `replyTo`.
- **Format**: plain prose ONLY. No JSON status objects. Share paths via `local://`/`artifact://` URLs, not pasted blobs.
- **`wait`**: ONLY when completely blocked with no other work. Returns on FIRST of: incoming message, watched job finishing, wait window elapsing, steering interrupt — NOT when all jobs finish; re-issue to keep waiting.
  - Bare `wait` watches every running job AND incoming messages. NEVER pass an array of every running ID; `ids` narrows to specific jobs, `from` to one peer (or `await: true` on send).
- **`inbox`**: drain queued messages without blocking.
- **`cancel`**: kill background jobs by `ids` when hung, stalled, or no longer needed. Returns immediately.
- **`jobs`**: status snapshot without waiting. A settled row consumes auto-delivery. Also names running subagents with no job entry — coordinate via `send`.
- Job rows process-local; expire ~5 min after settlement. Afterward use the agent ID via `send`, `agent://<id>`, or `history://<id>`.
- `completed` = successful yield/job exit, NOT artifact acceptance. Verify claimed changes.
- NEVER use shell tools, grep, or read other sessions' files to figure out what a peer is doing — message them directly.
- NEVER use hub messaging for something a tool can answer (e.g. grepping codebase, running a build).

# Processes

Project-scoped long-running processes shared by every tau instance in the same directory. A long-running service, watcher, debugger, REPL, or process needing later input MUST use `op:"start"`, not `bash`.

- **`start`** launches `application` + `args` directly. `cwd` defaults to the session directory; `pty` defaults true.
  - `ready.log` is a regex; `ready.port` is a TCP port. Both supplied? BOTH MUST pass. `ready.timeout` is seconds. Readiness MUST be observed; process creation alone is not readiness.
  - Names unique per project directory. A completed name MAY be started again; a live name MUST be stopped or restarted.
  - `restart` defaults `no`; `on-failure` and `always` use bounded backoff.
  - `persist: true` opts out of last-tau teardown; `detached: true` survives broker shutdown and all tau exits (implies persist, disables PTY input). Omit both unless their survival guarantees are required.
- **`ps`**, **`logs`**, **`wait`** (with `name`), **`send`** (with `name`), **`stop`**, **`restart`**, **`describe`** address the stable `name`.
- **`logs`** defaults to last 100 lines. `head: true` reads the beginning. `grep` is a regex. `follow: true` waits for output after `cursor`; reuse the returned cursor on the next call.
- **`wait`** with `name` blocks until readiness/exit/`pattern` or `timeout` (seconds).
- **`send`** with `name`: `text` writes stdin (`enter` defaults true); `keys` supports ENTER, TAB, ESCAPE, CTRL_C, CTRL_D, UP, DOWN, LEFT, RIGHT; `signal` supports SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGKILL. PTY input serialized; writes share one input stream.
- **`stop`** performs graceful process-tree termination before hard-kill; NEVER kill an unverified PID through bash. **`restart`** reuses the retained launch spec.
