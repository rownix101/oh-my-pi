/**
 * Shared types for dynamic workflows: background scripts that orchestrate
 * subagents (à la Claude Code dynamic workflows). The script body runs in the
 * eval JS runtime with `agent()` / `pipeline()` / `parallel()` / `phase()`
 * globals; this module tracks the run's phases, agents, tokens, and result so
 * the TUI and the model-facing `workflow` tool can observe and manage it.
 */

export interface WorkflowMeta {
	/** `meta.name` — stable identifier used for command names and titles. */
	name: string;
	/** `meta.description` — one-line summary shown in listings and approvals. */
	description?: string;
	/**
	 * Optional `meta.phases` — declared stage names shown in the progress view.
	 * Agents spawned while no explicit `phase()` has run land in `phases[0]`
	 * (or "default" when absent).
	 */
	phases?: string[];
}

/**
 * The session surface workflows need. Both the agent `ToolSession` and the
 * interactive `AgentSession` satisfy it structurally (they are the same object
 * at runtime); keeping this narrow lets the manager and dashboard accept
 * either without demanding the full tool-session shape.
 */
import type { AsyncJobManager } from "../async/job-manager";
import type { LocalProtocolOptions } from "../internal-urls";

export interface WorkflowSession {
	/** Absent on the interactive session type; callers fall back to process.cwd(). */
	readonly cwd?: string;
	readonly asyncJobManager?: AsyncJobManager;
	readonly localProtocolOptions?: LocalProtocolOptions;
	/** Minimal settings surface used by the eval bridges (`task.maxConcurrency`, …). */
	readonly settings?: { get(key: string): unknown };
	getAgentId?(): string | null | undefined;
	getSessionId?(): string | null | undefined;
	getArtifactsDir?(): string | null;
	getEvalKernelOwnerId?(): string | null | undefined;
}

export type WorkflowAgentStatus = "running" | "completed" | "failed" | "stopped";

export interface WorkflowAgentRecord {
	/**
	 * Stable identity of the `agent()` call (hash of prompt + options).
	 * Serves as the resume-cache key.
	 */
	callKey: string;
	/** Global start order across the run; drives resume-cache replay. */
	startIndex: number;
	/** Phase the agent was spawned in. */
	phase: string;
	status: WorkflowAgentStatus;
	prompt: string;
	agent?: string;
	label?: string;
	/** Subagent registry id, populated once the child starts. */
	subagentId?: string;
	model?: string;
	tokens?: number;
	contextTokens?: number;
	contextWindow?: number;
	cost?: number;
	durationMs?: number;
	toolCount?: number;
	/** Latest intent text while the agent runs (progress events). */
	lastIntent?: string;
	/** Current tool name while the agent runs (progress events). */
	currentTool?: string;
	startedAt: number;
	endedAt?: number;
	/** Final `agent()` resolved value (text form). */
	resultText?: string;
	/** Structured data when the call used a schema. */
	data?: unknown;
	/** Failure text when the agent errored (the call resolved to `null`). */
	error?: string;
	/** True when the result was replayed from the resume cache. */
	cached?: boolean;
}

export type WorkflowRunStatus = "running" | "paused" | "completed" | "failed" | "stopped";

export interface WorkflowRunPhase {
	name: string;
}

export interface WorkflowRun {
	runId: string;
	name: string;
	description?: string;
	status: WorkflowRunStatus;
	/** Absolute path of the persisted script for this run. */
	scriptPath: string;
	/** Background job id backing this run (delivery + cancellation). */
	jobId?: string;
	/** Input exposed to the script as the global `args`. */
	args?: unknown;
	phases: WorkflowRunPhase[];
	/** Phase new agents land in right now. */
	currentPhase: string;
	agents: WorkflowAgentRecord[];
	createdAt: number;
	startedAt?: number;
	endedAt?: number;
	/** Aggregate input/output tokens over finished agents. */
	tokenTotal: number;
	cost: number;
	/** The script's final expression (the report). */
	finalResult?: unknown;
	/** Run-level failure text when status is "failed". */
	error?: string;
	/** Cell stdout captured during the run (bounded). */
	outputText?: string;
	/** Total `agent()` calls started; capped at {@link MAX_AGENTS_PER_RUN}. */
	agentCount: number;
	/** Non-zero when the run was resumed from a prior run id. */
	resumedFrom?: string;
}

/** Subscription events emitted by the run manager. */
export type WorkflowRunEvent =
	| { type: "run-updated"; run: WorkflowRun }
	| { type: "agent-updated"; runId: string; agent: WorkflowAgentRecord }
	| { type: "run-settled"; runId: string; status: WorkflowRunStatus };

/** Default ceiling for concurrent workflow agents (Claude Code: 16). */
export const WORKFLOW_DEFAULT_MAX_CONCURRENCY = 16;
/** Absolute cap on `agent()` calls per run. */
export const WORKFLOW_MAX_AGENTS_PER_RUN = 1000;
/** The `meta.phases[0]` fallback when the script declares no phases. */
export const WORKFLOW_DEFAULT_PHASE = "default";
