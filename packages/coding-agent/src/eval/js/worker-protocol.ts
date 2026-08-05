import type { JsDisplayOutput } from "./shared/types";

export type { JsDisplayOutput } from "./shared/types";

export interface SessionSnapshot {
	cwd: string;
	sessionId: string;
	/**
	 * On-disk roots the helpers substitute for internal-URL schemes
	 * (e.g. `{ local: "/…/artifacts/local" }`). Lets `read`/`write`
	 * accept `local://…` paths instead of writing a literal `local:/` directory.
	 */
	localRoots?: Record<string, string>;
}

export interface RunErrorPayload {
	name?: string;
	message: string;
	stack?: string;
	isAbort?: boolean;
	isToolError?: boolean;
}

export type ToolReply = { ok: true; value: unknown } | { ok: false; error: RunErrorPayload };

export type WorkerInbound =
	| { type: "init"; snapshot: SessionSnapshot }
	| {
			type: "run";
			runId: string;
			code: string;
			filename: string;
			snapshot: SessionSnapshot;
			/**
			 * Per-run globals installed on the worker's globalThis before the cell
			 * runs (workflow `args`, browser tab handles, …). Overwrites previous
			 * assignments; callers own cleanup.
			 */
			globals?: Record<string, unknown>;
			/**
			 * Ship the cell's final expression value back to the host as a
			 * `result-value` message instead of rendering it as cell output.
			 * Workflow scripts return their report through this channel.
			 */
			captureResult?: boolean;
	  }
	| { type: "tool-reply"; id: string; reply: ToolReply }
	| { type: "close" };

export type WorkerOutbound =
	| { type: "ready" }
	| { type: "init-failed"; error: RunErrorPayload }
	| { type: "text"; runId: string; chunk: string }
	| { type: "display"; runId: string; output: JsDisplayOutput }
	| { type: "tool-call"; id: string; runId: string; name: string; args: unknown }
	| { type: "result-value"; runId: string; value: unknown }
	| { type: "result"; runId: string; ok: true }
	| { type: "result"; runId: string; ok: false; error: RunErrorPayload }
	| { type: "log"; level: "debug" | "warn" | "error"; msg: string; meta?: Record<string, unknown> }
	| { type: "closed" };

export interface Transport {
	send(msg: WorkerOutbound): void;
	onMessage(handler: (msg: WorkerInbound) => void): () => void;
	close(): void;
}
