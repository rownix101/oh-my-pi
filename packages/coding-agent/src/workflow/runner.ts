/**
 * Workflow script runner.
 *
 * Executes a workflow script body in the eval JS runtime (a dedicated worker
 * per run) with `args` injected as a global, captures the script's final
 * expression as the report, and maps every bridge event — `phase()` switches
 * and `agent()` progress — onto the run's phase/agent records. A per-run
 * interceptor provides:
 *
 *  - resume: `agent()` calls with unchanged inputs replay from the cache,
 *    stopping at the first agent that didn't finish (Claude Code replay order);
 *  - failure semantics: an `agent()` call that fails resolves to `null` (the
 *    record keeps the error) instead of throwing, matching the workflow docs;
 *  - caps: ≤ {@link WORKFLOW_DEFAULT_MAX_CONCURRENCY} concurrent agents and
 *    {@link WORKFLOW_MAX_AGENTS_PER_RUN} total per run.
 */
import type { EvalAgentResult } from "../eval/agent-bridge";
import { EVAL_AGENT_BRIDGE_NAME } from "../eval/agent-bridge";
import { resolveEvalUrlRoots } from "../eval/backend";
import { EVAL_CONCURRENCY_BRIDGE_NAME } from "../eval/concurrency-bridge";
import { executeInVmContext } from "../eval/js/context-manager";
import type { JsStatusEvent } from "../eval/js/shared/types";
import type { ToolSession } from "../tools";
import { ToolError } from "../tools/tool-errors";
import { type WorkflowAgentCache, type WorkflowAgentCallIdentity, workflowAgentCallKey } from "./cache";
import {
	WORKFLOW_DEFAULT_MAX_CONCURRENCY,
	WORKFLOW_DEFAULT_PHASE,
	WORKFLOW_MAX_AGENTS_PER_RUN,
	type WorkflowAgentRecord,
	type WorkflowAgentStatus,
	type WorkflowSession,
} from "./types";

const MAX_OUTPUT_TEXT = 64 * 1024;

/** Narrow events the runner emits; the manager folds them into the run record. */
export type WorkflowRunBodyEvent =
	| { type: "phase-changed"; phase: string }
	| { type: "agent-updated"; agent: WorkflowAgentRecord };

export interface WorkflowRunBodyOptions {
	session: WorkflowSession;
	runId: string;
	sessionId: string;
	cwd: string;
	/** Script body with the meta declaration blanked out. */
	body: string;
	/** Value exposed to the script as the global `args`. */
	args?: unknown;
	signal?: AbortSignal;
	/** Resume cache; empty for fresh runs. */
	cache?: WorkflowAgentCache;
	/** Declared phases from `meta.phases`. */
	phases: string[];
	/** Callback for run events (the manager routes these to subscribers + store). */
	emit: (event: WorkflowRunBodyEvent) => void;
}

export interface WorkflowRunBodyResult {
	result?: unknown;
	error?: string;
	cancelled: boolean;
	outputText: string;
}

interface AgentCallState {
	key: string;
	startIndex: number;
	phase: string;
	startedAt: number;
	lastProgress?: JsStatusEvent;
}

/** Status mapping from subagent progress events to run records. */
function mapAgentProgressStatus(status: string | undefined): WorkflowAgentStatus | undefined {
	if (status === "failed") return "failed";
	if (status === "aborted") return "stopped";
	if (status === "completed") return "completed";
	return undefined;
}

function errorMessage(error: unknown): string {
	if (error instanceof Error) return error.message;
	return String(error);
}

export async function runWorkflowBody(options: WorkflowRunBodyOptions): Promise<WorkflowRunBodyResult> {
	const { session, runId, sessionId, cwd, body, args, signal, cache, phases, emit } = options;

	const currentPhase = { value: phases[0] ?? WORKFLOW_DEFAULT_PHASE };
	// Fresh calls continue past every cached start index so replayed entries
	// keep their original order and never collide with live ones.
	let nextStartIndex = 0;
	if (cache) {
		for (const entry of cache.entries) nextStartIndex = Math.max(nextStartIndex, entry.startIndex + 1);
	}
	const agentCount = { n: 0 };
	/** Live records keyed by call key. */
	const records = new Map<string, WorkflowAgentRecord>();
	let outputText = "";
	let finalResult: unknown;
	let failure: string | undefined;

	const pushOutput = (chunk: string): void => {
		if (outputText.length >= MAX_OUTPUT_TEXT) return;
		outputText = outputText + chunk;
		if (outputText.length > MAX_OUTPUT_TEXT) outputText = outputText.slice(0, MAX_OUTPUT_TEXT);
	};

	const emitAgent = (record: WorkflowAgentRecord): void => {
		emit({ type: "agent-updated", agent: record });
	};

	/** Update a record from an `op: "agent"` progress event. */
	const applyProgress = (record: WorkflowAgentRecord, event: JsStatusEvent): void => {
		const id = typeof event.id === "string" ? event.id : undefined;
		if (id !== undefined) record.subagentId = id;
		if (typeof event.agent === "string") record.agent = event.agent;
		if (typeof event.model === "string") record.model = event.model;
		if (typeof event.tokens === "number") record.tokens = event.tokens;
		if (typeof event.contextTokens === "number") record.contextTokens = event.contextTokens;
		if (typeof event.contextWindow === "number") record.contextWindow = event.contextWindow;
		if (typeof event.cost === "number") record.cost = event.cost;
		if (typeof event.durationMs === "number") record.durationMs = event.durationMs;
		if (typeof event.toolCount === "number") record.toolCount = event.toolCount;
		if (typeof event.lastIntent === "string") record.lastIntent = event.lastIntent;
		if (typeof event.currentTool === "string") record.currentTool = event.currentTool;
		const mapped = mapAgentProgressStatus(typeof event.status === "string" ? event.status : undefined);
		if (mapped !== undefined && record.status === "running") record.status = mapped;
	};

	/** Run one `agent()` bridge call with caching, failure→null, and tracking. */
	const runAgentCall = async (
		args: unknown,
		next: (name: string, args: unknown, emitStatus?: (event: JsStatusEvent) => void) => Promise<unknown>,
	): Promise<unknown> => {
		const identity = args as WorkflowAgentCallIdentity;
		const key = workflowAgentCallKey(identity);

		// Resume replay: serve finished entries started before the first
		// unfinished agent; everything from there on runs live.
		if (cache) {
			const entry = cache.lookup(key);
			if (entry?.finished && cache.replayable(entry.startIndex)) {
				const record: WorkflowAgentRecord = {
					callKey: key,
					startIndex: entry.startIndex,
					phase: currentPhase.value,
					status: "completed",
					prompt: identity.prompt,
					...(identity.agent !== undefined ? { agent: identity.agent } : {}),
					...(identity.label !== undefined ? { label: identity.label } : {}),
					startedAt: Date.now(),
					endedAt: Date.now(),
					cached: true,
					resultText: entry.result.text,
					...(entry.result.data !== undefined ? { data: entry.result.data } : {}),
				};
				records.set(key, record);
				emitAgent(record);
				return entry.result;
			}
		}

		if (agentCount.n >= WORKFLOW_MAX_AGENTS_PER_RUN) {
			throw new ToolError(
				`workflow agent cap exceeded: ${WORKFLOW_MAX_AGENTS_PER_RUN} agent() calls per run. Split the run into smaller workflows.`,
			);
		}

		const state: AgentCallState = {
			key,
			startIndex: nextStartIndex++,
			phase: currentPhase.value,
			startedAt: Date.now(),
		};
		agentCount.n++;
		const record: WorkflowAgentRecord = {
			callKey: key,
			startIndex: state.startIndex,
			phase: state.phase,
			status: "running",
			prompt: identity.prompt,
			...(identity.agent !== undefined ? { agent: identity.agent } : {}),
			...(identity.label !== undefined ? { label: identity.label } : {}),
			startedAt: state.startedAt,
		};
		records.set(key, record);
		emitAgent(record);

		try {
			const value = (await next(EVAL_AGENT_BRIDGE_NAME, args, event => {
				if (event.op !== "agent") return;
				state.lastProgress = event;
				applyProgress(record, event);
				emitAgent(record);
			})) as EvalAgentResult;

			record.status = "completed";
			record.endedAt = Date.now();
			if (record.durationMs === undefined) record.durationMs = record.endedAt - record.startedAt;
			record.resultText = value.text;
			if (value.data !== undefined) record.data = value.data;
			if (value.details?.id !== undefined) record.subagentId = value.details.id;
			if (typeof value.details?.model === "string") record.model = value.details.model;
			if (cache) cache.record(key, state.startIndex, value);
			emitAgent(record);
			return value;
		} catch (error) {
			record.status = "failed";
			record.endedAt = Date.now();
			record.error = errorMessage(error);
			emitAgent(record);
			// Claude Code semantics: a failed/stopped agent() call resolves to
			// `null` (the prelude's non-handle path returns `null` for a null
			// bridge value), so scripts can `.filter(Boolean)`.
			return null;
		}
	};

	const interceptTool = async (
		name: string,
		args: unknown,
		next: (name: string, args: unknown, emitStatus?: (event: JsStatusEvent) => void) => Promise<unknown>,
	): Promise<unknown> => {
		if (name === EVAL_AGENT_BRIDGE_NAME) {
			return runAgentCall(args, next);
		}
		if (name === EVAL_CONCURRENCY_BRIDGE_NAME) {
			// Clamp the pool to the workflow ceiling even when the session sets
			// `task.maxConcurrency = 0` (unbounded).
			const raw = (await next(name, args)) as { limit?: unknown } | null;
			const parsed = Number(raw && typeof raw === "object" ? raw.limit : raw);
			const limit =
				Number.isFinite(parsed) && parsed > 0
					? Math.min(Math.trunc(parsed), WORKFLOW_DEFAULT_MAX_CONCURRENCY)
					: WORKFLOW_DEFAULT_MAX_CONCURRENCY;
			return { limit };
		}
		return next(name, args);
	};

	const handleStatus = (event: JsStatusEvent): void => {
		if (event.op === "phase" && typeof event.title === "string") {
			currentPhase.value = event.title;
			emit({ type: "phase-changed", phase: event.title });
			return;
		}
		if (event.op === "log" && typeof event.message === "string") {
			pushOutput(`${event.message}\n`);
			return;
		}
	};

	try {
		await executeInVmContext({
			sessionKey: `workflow-${runId}`,
			sessionId,
			ownerId: session.getEvalKernelOwnerId?.() ?? undefined,
			cwd,
			// The eval worker's tool bridge needs the full tool-session shape;
			// both entry points pass the real AgentSession/ToolSession object.
			session: session as ToolSession,
			localRoots: resolveEvalUrlRoots(session as ToolSession),
			globals: { args },
			captureResult: true,
			code: body,
			filename: `workflow-${runId}.js`,
			runState: {
				signal,
				onText: pushOutput,
				onDisplay: output => {
					if (output.type === "status") handleStatus(output.event);
				},
				onFinalValue: value => {
					finalResult = value;
				},
				interceptTool,
			},
		});
		return { result: finalResult, cancelled: Boolean(signal?.aborted), outputText };
	} catch (error) {
		if (signal?.aborted) {
			return { cancelled: true, outputText };
		}
		failure = errorMessage(error);
		return { error: failure, cancelled: false, outputText };
	}
}
