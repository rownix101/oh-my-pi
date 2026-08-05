/**
 * Workflow run manager.
 *
 * Owns the live run records for one session: launching runs (persisting the
 * script, registering the background job that executes and delivers the
 * report), folding runner events into the run snapshot, stop/pause/resume, and
 * subscriptions for the `/workflows` view. Runs persist under the session's
 * artifacts dir so the dashboard and `resumeFromRunId` survive within the
 * session.
 */
import { logger, Snowflake } from "@oh-my-tau/pi-utils";
import { ToolError } from "../tools/tool-errors";
import { WorkflowAgentCache } from "./cache";
import { metaFromFilename, splitWorkflowSource, validateWorkflowName } from "./meta";
import { createWorkflowRunStore, type WorkflowRunStore } from "./run-store";
import { runWorkflowBody, type WorkflowRunBodyEvent, type WorkflowRunBodyResult } from "./runner";
import {
	WORKFLOW_DEFAULT_PHASE,
	type WorkflowMeta,
	type WorkflowRun,
	type WorkflowRunEvent,
	type WorkflowSession,
} from "./types";

export interface WorkflowLaunchInput {
	/** Resolved script source (inline script, saved file, or bundled). */
	source: string;
	/** Optional originating file path (saved/bundled) — the persisted copy wins for the run. */
	scriptPath?: string;
	/** Input exposed to the script as the global `args`. */
	args?: unknown;
	/** Replay cached agent results from a prior run in this session. */
	resumeFromRunId?: string;
}

export interface WorkflowLaunchResult {
	runId: string;
	jobId?: string;
	scriptPath: string;
	meta: WorkflowMeta;
	error?: string;
}

/** Bound report text cap before the async-delivery artifact spill takes over. */
const REPORT_INLINE_MAX = 20_000;

const managers = new WeakMap<WorkflowSession, WorkflowManager>();

/** Session-scoped manager singleton (tools and slash commands share it). */
export function getWorkflowManager(session: WorkflowSession): WorkflowManager {
	let manager = managers.get(session);
	if (!manager) {
		manager = new WorkflowManager(session);
		managers.set(session, manager);
	}
	return manager;
}

export class WorkflowManager {
	readonly #session: WorkflowSession;
	readonly #store: WorkflowRunStore;
	readonly #runs = new Map<string, WorkflowRun>();
	readonly #caches = new Map<string, WorkflowAgentCache>();
	readonly #subscribers = new Set<(event: WorkflowRunEvent) => void>();
	#seededDisk = false;

	constructor(session: WorkflowSession) {
		this.#session = session;
		this.#store = createWorkflowRunStore(session);
	}

	get session(): WorkflowSession {
		return this.#session;
	}

	subscribe(callback: (event: WorkflowRunEvent) => void): () => void {
		this.#subscribers.add(callback);
		return () => this.#subscribers.delete(callback);
	}

	getRun(runId: string): WorkflowRun | undefined {
		return this.#runs.get(runId);
	}

	/** Live runs plus persisted runs from earlier in this session. */
	async listRuns(): Promise<WorkflowRun[]> {
		if (!this.#seededDisk) {
			this.#seededDisk = true;
			for (const run of await this.#store.list()) {
				if (!this.#runs.has(run.runId)) this.#runs.set(run.runId, run);
			}
		}
		return [...this.#runs.values()].sort((a, b) => b.createdAt - a.createdAt);
	}

	async launch(input: WorkflowLaunchInput): Promise<WorkflowLaunchResult> {
		const { source, scriptPath, args, resumeFromRunId } = input;
		const split = splitWorkflowSource(source);
		const fallbackName = scriptPath
			? (scriptPath.split(/[\\/]/).pop()?.replace(/\.js$/, "") ?? "workflow")
			: "workflow";
		const meta: WorkflowMeta = split.meta ?? metaFromFilename(fallbackName, source);
		const nameError = validateWorkflowName(meta.name);
		if (nameError) {
			return { runId: "", scriptPath: "", meta, error: `invalid workflow meta: ${nameError}` };
		}
		if (!split.body.trim()) {
			return { runId: "", scriptPath: "", meta, error: "workflow script has no body to run" };
		}

		const runId = `wf-${Snowflake.next()}`;
		const persistedPath = await this.#store.writeScript(runId, source);
		const phases = meta.phases && meta.phases.length > 0 ? meta.phases : [WORKFLOW_DEFAULT_PHASE];
		const run: WorkflowRun = {
			runId,
			name: meta.name,
			...(meta.description !== undefined ? { description: meta.description } : {}),
			status: "running",
			scriptPath: persistedPath,
			...(args !== undefined ? { args } : {}),
			phases: phases.map(name => ({ name })),
			currentPhase: phases[0],
			agents: [],
			createdAt: Date.now(),
			startedAt: Date.now(),
			tokenTotal: 0,
			cost: 0,
			agentCount: 0,
			...(resumeFromRunId !== undefined ? { resumedFrom: resumeFromRunId } : {}),
		};
		this.#runs.set(runId, run);
		this.#emit({ type: "run-updated", run });

		const manager = this.#session.asyncJobManager;
		if (!manager) {
			run.status = "failed";
			run.error = "background jobs are disabled in this session; enable async jobs to run workflows";
			run.endedAt = Date.now();
			this.#emit({ type: "run-updated", run });
			return { runId, scriptPath: persistedPath, meta, error: run.error };
		}

		const jobId = manager.register(
			"task",
			`Workflow ${meta.name}`,
			async ctx => {
				const cache = await this.#resumeCache(resumeFromRunId);
				this.#caches.set(runId, cache);
				const bodyResult = await runWorkflowBody({
					session: this.#session,
					runId,
					sessionId: this.#session.getSessionId?.() ?? runId,
					cwd: this.#session.cwd ?? process.cwd(),
					body: split.body,
					args,
					signal: ctx.signal,
					cache,
					phases,
					emit: event => this.#applyBodyEvent(runId, event),
				});
				this.#finalize(runId, bodyResult);
				return formatWorkflowReport(run, bodyResult);
			},
			{ ownerId: this.#session.getAgentId?.() ?? undefined },
		);
		run.jobId = jobId;
		this.#emit({ type: "run-updated", run });
		return { runId, jobId, scriptPath: persistedPath, meta };
	}

	/** Stop a run (agents aborted; completed results remain replayable). */
	async stop(runId: string): Promise<boolean> {
		return this.#terminate(runId, "stopped");
	}

	/** Pause a run; `resume()` relaunches it replaying the cache. */
	async pause(runId: string): Promise<boolean> {
		return this.#terminate(runId, "paused");
	}

	/** Relaunch a finished/stopped/paused run as a new run with cached replay. */
	async resume(runId: string, args?: unknown): Promise<WorkflowLaunchResult> {
		const run = this.#runs.get(runId);
		if (!run) return { runId: "", scriptPath: "", meta: { name: "workflow" }, error: `unknown run ${runId}` };
		if (run.status === "running") {
			return { runId: "", scriptPath: "", meta: { name: run.name }, error: `run ${runId} is still running` };
		}
		let source: string;
		try {
			source = await Bun.file(run.scriptPath).text();
		} catch {
			return { runId: "", scriptPath: "", meta: { name: run.name }, error: `run script missing: ${run.scriptPath}` };
		}
		return this.launch({ source, scriptPath: run.scriptPath, args, resumeFromRunId: runId });
	}

	/** Force one agent to re-run on the next resume (drop its cache entry). */
	async restartAgent(runId: string, callKey: string): Promise<boolean> {
		const cache = this.#caches.get(runId);
		if (!cache) return false;
		cache.delete(callKey);
		await this.#store.writeCache(runId, cache);
		return true;
	}

	async #terminate(runId: string, status: "stopped" | "paused"): Promise<boolean> {
		const run = this.#runs.get(runId);
		if (run?.status !== "running") return false;
		if (run.jobId) {
			this.#session.asyncJobManager?.cancel(run.jobId, { ownerId: this.#session.getAgentId?.() ?? undefined });
		}
		run.status = status;
		run.endedAt = Date.now();
		this.#emit({ type: "run-updated", run });
		await this.#store.writeSnapshot(run);
		return true;
	}

	async #resumeCache(resumeFromRunId: string | undefined): Promise<WorkflowAgentCache> {
		if (!resumeFromRunId) return new WorkflowAgentCache();
		const live = this.#caches.get(resumeFromRunId);
		if (live) return live;
		const loaded = await this.#store.load(resumeFromRunId);
		return loaded?.cache ?? new WorkflowAgentCache();
	}

	#applyBodyEvent(runId: string, event: WorkflowRunBodyEvent): void {
		const run = this.#runs.get(runId);
		if (!run) return;
		if (event.type === "phase-changed") {
			run.currentPhase = event.phase;
			if (!run.phases.some(p => p.name === event.phase)) run.phases.push({ name: event.phase });
			this.#emit({ type: "run-updated", run });
			return;
		}
		const index = run.agents.findIndex(a => a.callKey === event.agent.callKey);
		if (index >= 0) run.agents[index] = event.agent;
		else run.agents.push(event.agent);
		run.agentCount = run.agents.length;
		run.tokenTotal = run.agents.reduce((sum, a) => sum + (a.tokens ?? 0), 0);
		run.cost = run.agents.reduce((sum, a) => sum + (a.cost ?? 0), 0);
		this.#emit({ type: "agent-updated", runId, agent: event.agent });
	}

	#finalize(runId: string, bodyResult: WorkflowRunBodyResult): void {
		const run = this.#runs.get(runId);
		if (!run) return;
		if (bodyResult.outputText) run.outputText = bodyResult.outputText;
		if (bodyResult.cancelled && run.status === "running") {
			run.status = "stopped";
		} else if (bodyResult.error !== undefined) {
			run.status = "failed";
			run.error = bodyResult.error;
		} else if (run.status === "running") {
			run.status = "completed";
			run.finalResult = bodyResult.result;
		}
		run.endedAt = Date.now();
		this.#emit({ type: "run-updated", run });
		this.#emit({ type: "run-settled", runId, status: run.status });
		void this.#persist(runId);
	}

	async #persist(runId: string): Promise<void> {
		const run = this.#runs.get(runId);
		const cache = this.#caches.get(runId);
		if (!run) return;
		try {
			await this.#store.writeSnapshot(run);
			if (cache) await this.#store.writeCache(runId, cache);
		} catch (error) {
			logger.warn("workflow run persist failed", {
				runId,
				error: error instanceof Error ? error.message : String(error),
			});
		}
	}

	#emit(event: WorkflowRunEvent): void {
		for (const callback of this.#subscribers) {
			try {
				callback(event);
			} catch (error) {
				logger.warn("workflow subscriber error", { error: error instanceof Error ? error.message : String(error) });
			}
		}
	}
}

/** Build the delivered report text for the background job. */
export function formatWorkflowReport(run: WorkflowRun, bodyResult: WorkflowRunBodyResult): string {
	const elapsed = run.startedAt !== undefined ? Math.max(0, (run.endedAt ?? Date.now()) - run.startedAt) : 0;
	const seconds = Math.round(elapsed / 1000);
	const agentCount = run.agents.filter(a => a.status !== "running").length;
	const summary = `Workflow ${run.name} ${run.status} in ${seconds}s · ${agentCount} agent${agentCount === 1 ? "" : "s"} · ${run.tokenTotal} tokens`;
	if (bodyResult.error !== undefined) {
		return `${summary}\n\n${bodyResult.error}`;
	}
	const result = bodyResult.result;
	if (result === undefined) {
		const output = bodyResult.outputText.trim();
		return output ? `${summary}\n\n${output}` : `${summary}\n\n(no result returned by the workflow script)`;
	}
	if (typeof result === "string") {
		const text = result.trim();
		return text.length > REPORT_INLINE_MAX
			? `${summary}\n\n${text.slice(0, REPORT_INLINE_MAX)}…`
			: `${summary}\n\n${text}`;
	}
	let json: string;
	try {
		json = JSON.stringify(result, null, 2);
	} catch {
		json = String(result);
	}
	return json.length > REPORT_INLINE_MAX
		? `${summary}\n\n${json.slice(0, REPORT_INLINE_MAX)}…`
		: `${summary}\n\n${json}`;
}

/** Validate the tool-level input before launch (shared by the tool and tests). */
export function requireAsyncJobs(session: WorkflowSession): void {
	if (!session.asyncJobManager) {
		throw new ToolError("Workflows require background jobs; enable async jobs for this session.");
	}
}
