import { describe, expect, it } from "bun:test";
import type { EvalAgentResult } from "../../src/eval/agent-bridge";
import { WorkflowAgentCache, type WorkflowAgentCacheEntry, workflowAgentCallKey } from "../../src/workflow/cache";

function result(text: string): EvalAgentResult {
	return { text, details: { agent: "default", id: `sub-${text}`, structured: false } };
}

function entry(
	key: string,
	startIndex: number,
	finished: boolean,
	text = `result-${key}-${startIndex}`,
): WorkflowAgentCacheEntry {
	return { key, startIndex, finished, result: result(text) };
}

describe("workflowAgentCallKey", () => {
	it("is stable across calls with equal inputs", () => {
		const a = workflowAgentCallKey({ prompt: "do the thing", label: "x" });
		const b = workflowAgentCallKey({ prompt: "do the thing", label: "x" });
		expect(a).toBe(b);
	});

	it("differs when any input changes", () => {
		const base = { prompt: "p", agent: "reviewer" };
		expect(workflowAgentCallKey(base)).not.toBe(workflowAgentCallKey({ ...base, label: "l" }));
		expect(workflowAgentCallKey(base)).not.toBe(workflowAgentCallKey({ ...base, prompt: "q" }));
		expect(workflowAgentCallKey(base)).not.toBe(workflowAgentCallKey({ ...base, schema: { type: "object" } }));
	});
});

describe("WorkflowAgentCache replay rules", () => {
	it("replays finished entries before the first unfinished one", () => {
		const cache = new WorkflowAgentCache([
			entry("a", 0, true),
			entry("b", 1, false), // stopped mid-run
			entry("c", 2, true), // started after b → must re-run
		]);
		expect(cache.replayable(0)).toBe(true);
		expect(cache.replayable(1)).toBe(false);
		expect(cache.replayable(2)).toBe(false);
		expect(cache.firstUnfinishedIndex).toBe(1);
	});

	it("replays everything when every recorded agent finished", () => {
		const cache = new WorkflowAgentCache([entry("a", 0, true), entry("b", 1, true)]);
		expect(cache.replayable(0)).toBe(true);
		expect(cache.replayable(1)).toBe(true);
		expect(cache.firstUnfinishedIndex).toBe(Number.POSITIVE_INFINITY);
	});

	it("records a finished result by key, overwriting an unfinished entry", () => {
		const cache = new WorkflowAgentCache([entry("a", 0, false)]);
		expect(cache.replayable(0)).toBe(false);
		cache.record("a", 5, result("done"));
		expect(cache.replayable(5)).toBe(true);
		expect(cache.firstUnfinishedIndex).toBe(Number.POSITIVE_INFINITY);
	});

	it("delete() drops an entry so it re-runs on resume", () => {
		const cache = new WorkflowAgentCache([entry("a", 0, true)]);
		expect(cache.lookup("a")).toBeDefined();
		cache.delete("a");
		expect(cache.lookup("a")).toBeUndefined();
		expect(cache.size).toBe(0);
	});
});
