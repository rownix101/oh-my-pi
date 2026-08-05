/**
 * On-disk persistence for workflow runs.
 *
 * Each run owns a directory under the session's artifacts root:
 *
 *   <artifactsDir>/workflows/<runId>/script.js   — the exact script that launched
 *   <artifactsDir>/workflows/<runId>/run.json    — latest run snapshot (throttled)
 *   <artifactsDir>/workflows/<runId>/cache.json  — resume-cache entries
 *
 * Runs share the session lifetime (like eval artifacts and `local://`), which
 * matches the "resume within the same session" contract: a new session starts
 * workflows fresh, and saved scripts are the reusable unit across sessions.
 */
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { isEnoent, logger } from "@oh-my-tau/pi-utils";
import { WorkflowAgentCache, type WorkflowAgentCacheEntry } from "./cache";
import type { WorkflowRun, WorkflowSession } from "./types";

const WORKFLOWS_SUBDIR = "workflows";

export function workflowRunsRoot(session: WorkflowSession): string {
	const artifactsDir = session.getArtifactsDir?.() ?? null;
	if (artifactsDir) return path.join(artifactsDir, WORKFLOWS_SUBDIR);
	// In-memory sessions (SDK embedding without a session file): stable temp root.
	return path.join(os.tmpdir(), "tau-workflows", session.getSessionId?.() ?? "unknown");
}

export function workflowRunDir(session: WorkflowSession, runId: string): string {
	return path.join(workflowRunsRoot(session), runId);
}

export interface WorkflowRunStore {
	/** Persist the launching script; returns the absolute script path. */
	writeScript(runId: string, source: string): Promise<string>;
	/** Persist a run snapshot (callers throttle). */
	writeSnapshot(run: WorkflowRun): Promise<void>;
	/** Persist the resume cache. */
	writeCache(runId: string, cache: WorkflowAgentCache): Promise<void>;
	/** Load a run's snapshot + cache from disk, or null when absent. */
	load(runId: string): Promise<{ run: WorkflowRun; cache: WorkflowAgentCache } | null>;
	/** List persisted runs, newest first. */
	list(): Promise<WorkflowRun[]>;
}

export function createWorkflowRunStore(session: WorkflowSession): WorkflowRunStore {
	const root = workflowRunsRoot(session);

	const runPath = (runId: string): string => path.join(root, runId);
	const scriptPathFor = (runId: string): string => path.join(runPath(runId), "script.js");
	const snapshotPathFor = (runId: string): string => path.join(runPath(runId), "run.json");
	const cachePathFor = (runId: string): string => path.join(runPath(runId), "cache.json");

	return {
		async writeScript(runId, source) {
			const dir = runPath(runId);
			await fs.mkdir(dir, { recursive: true });
			await fs.writeFile(scriptPathFor(runId), source, "utf8");
			return scriptPathFor(runId);
		},
		async writeSnapshot(run) {
			await fs.mkdir(runPath(run.runId), { recursive: true });
			await fs.writeFile(snapshotPathFor(run.runId), JSON.stringify(run, null, 2), "utf8");
		},
		async writeCache(runId, cache) {
			if (cache.size === 0) return;
			await fs.mkdir(runPath(runId), { recursive: true });
			await fs.writeFile(cachePathFor(runId), JSON.stringify({ entries: cache.entries }, null, 2), "utf8");
		},
		async load(runId) {
			try {
				const [snapshotRaw, cacheRaw] = await Promise.all([
					fs.readFile(snapshotPathFor(runId), "utf8"),
					fs.readFile(cachePathFor(runId), "utf8").catch(() => null),
				]);
				const run = JSON.parse(snapshotRaw) as WorkflowRun;
				let cache = new WorkflowAgentCache();
				if (cacheRaw) {
					const parsed = JSON.parse(cacheRaw) as { entries?: WorkflowAgentCacheEntry[] };
					cache = new WorkflowAgentCache(parsed.entries ?? []);
				}
				return { run, cache };
			} catch (error) {
				if (isEnoent(error)) return null;
				logger.warn("workflow run load failed", {
					runId,
					error: error instanceof Error ? error.message : String(error),
				});
				return null;
			}
		},
		async list() {
			try {
				const entries = await fs.readdir(root, { withFileTypes: true });
				const runs: WorkflowRun[] = [];
				await Promise.all(
					entries
						.filter(e => e.isDirectory())
						.map(async e => {
							try {
								const raw = await fs.readFile(path.join(root, e.name, "run.json"), "utf8");
								runs.push(JSON.parse(raw) as WorkflowRun);
							} catch (error) {
								if (!isEnoent(error)) {
									logger.debug("workflow run.json unreadable", { runId: e.name });
								}
							}
						}),
				);
				return runs.sort((a, b) => b.createdAt - a.createdAt);
			} catch (error) {
				if (isEnoent(error)) return [];
				logger.warn("workflow run list failed", { error: error instanceof Error ? error.message : String(error) });
				return [];
			}
		},
	};
}
