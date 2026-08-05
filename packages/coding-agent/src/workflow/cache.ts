/**
 * Resume cache for workflow runs.
 *
 * On resume (`resumeFromRunId`), the script re-runs from the top while
 * `agent()` calls with unchanged inputs replay from this cache. Replay follows
 * the order agents started: cached results stop at the first agent that didn't
 * finish, and every agent that started after that one runs again — even if it
 * completed. That rule is why a workflow that fans work out across many small
 * agents preserves more progress than one long agent.
 */
import type { EvalAgentResult } from "../eval/agent-bridge";

export interface WorkflowAgentCacheEntry {
	/** Stable call identity (see {@link workflowAgentCallKey}). */
	key: string;
	/** Global start order in the run that produced this entry. */
	startIndex: number;
	/** True when the agent call completed; running/stopped entries do not survive. */
	finished: boolean;
	/** The resolved `agent()` value, shaped like an eval `EvalAgentResult`. */
	result: EvalAgentResult;
}

export interface WorkflowAgentCallIdentity {
	prompt: string;
	agent?: string;
	label?: string;
	schema?: unknown;
	schemaMode?: string;
	isolated?: boolean;
	apply?: boolean;
	merge?: boolean;
}

/** Stable key for an `agent()` call: prompt + every option that changes the result. */
export function workflowAgentCallKey(identity: WorkflowAgentCallIdentity): string {
	const canonical = JSON.stringify({
		prompt: identity.prompt,
		agent: identity.agent,
		label: identity.label,
		// Schema objects are compared by source text — structurally-equal schemas
		// written differently are treated as different calls, which is the safe
		// direction (a changed schema must re-run, never replay stale data).
		schema: identity.schema,
		schemaMode: identity.schemaMode,
		isolated: identity.isolated ?? false,
		apply: identity.apply ?? false,
		merge: identity.merge ?? false,
	});
	return sha256Hex(canonical);
}

export function sha256Hex(input: string): string {
	const digest = Bun.CryptoHasher.hash("sha256", input);
	return Buffer.from(digest).toString("hex");
}

/**
 * Ordered, resumable store of agent-call results for one run. Entries are
 * immutable once recorded; the replay cutoff is derived from
 * {@link firstUnfinishedIndex}.
 */
export class WorkflowAgentCache {
	readonly #byKey = new Map<string, WorkflowAgentCacheEntry>();
	/** Start order: entries sorted by their recorded `startIndex`. */
	#order: WorkflowAgentCacheEntry[] = [];

	constructor(entries: Iterable<WorkflowAgentCacheEntry> = []) {
		for (const entry of entries) {
			this.#byKey.set(entry.key, entry);
		}
		this.#reorder();
	}

	get size(): number {
		return this.#byKey.size;
	}

	/** All entries in start order (for persistence). */
	get entries(): WorkflowAgentCacheEntry[] {
		return [...this.#order];
	}

	lookup(key: string): WorkflowAgentCacheEntry | undefined {
		return this.#byKey.get(key);
	}

	record(key: string, startIndex: number, result: EvalAgentResult): void {
		this.#byKey.set(key, { key, startIndex, finished: true, result });
		this.#reorder();
	}

	/** Drop one entry (restart a failed agent). */
	delete(key: string): void {
		this.#byKey.delete(key);
		this.#reorder();
	}

	/**
	 * Index of the first started agent that did not finish — the resume
	 * cutoff. `Infinity` when every recorded agent finished. Agents started
	 * before this index replay from cache; from here on, everything runs live.
	 */
	get firstUnfinishedIndex(): number {
		for (const entry of this.#order) {
			if (!entry.finished) return entry.startIndex;
		}
		return Number.POSITIVE_INFINITY;
	}

	/** Whether the entry at `startIndex` may be replayed. */
	replayable(startIndex: number): boolean {
		return startIndex < this.firstUnfinishedIndex;
	}

	#reorder(): void {
		this.#order = [...this.#byKey.values()].sort((a, b) => a.startIndex - b.startIndex);
	}
}
