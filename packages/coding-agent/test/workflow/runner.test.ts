import { afterEach, beforeEach, describe, expect, it, vi } from "bun:test";
import { Settings } from "../../src/config/settings";
import type { EvalAgentResult } from "../../src/eval/agent-bridge";
import { disposeAllVmContexts, setJsEvalWorkerThreadForTests } from "../../src/eval/js/context-manager";
import * as toolBridge from "../../src/eval/js/tool-bridge";
import { WorkflowAgentCache, workflowAgentCallKey } from "../../src/workflow/cache";
import { splitWorkflowSource } from "../../src/workflow/meta";
import { runWorkflowBody, type WorkflowRunBodyEvent } from "../../src/workflow/runner";
import type { WorkflowAgentRecord, WorkflowSession } from "../../src/workflow/types";

let restoreWorkerThread: boolean;

beforeEach(() => {
	restoreWorkerThread = setJsEvalWorkerThreadForTests(true);
	vi.restoreAllMocks();
});

afterEach(async () => {
	await disposeAllVmContexts();
	setJsEvalWorkerThreadForTests(restoreWorkerThread);
	vi.restoreAllMocks();
});

function makeSession(cwd: string): WorkflowSession {
	return {
		cwd,
		settings: Settings.isolated({
			"async.enabled": false,
			"task.isolation.mode": "none",
			"task.enableLsp": true,
		}),
		getArtifactsDir: () => null,
		getSessionId: () => "workflow-test-session",
		getEvalKernelOwnerId: () => "workflow-test-owner",
	};
}

/** Run a workflow script body through the real worker, spying on the bridge. */
async function runBody(
	session: WorkflowSession,
	runId: string,
	source: string,
	options: { args?: unknown; cache?: WorkflowAgentCache } = {},
): Promise<{ result?: unknown; events: WorkflowRunBodyEvent[]; error?: string; cancelled: boolean }> {
	const { meta, body } = splitWorkflowSource(source);
	const events: WorkflowRunBodyEvent[] = [];
	const outcome = await runWorkflowBody({
		session,
		runId,
		sessionId: "workflow-test-session",
		cwd: session.cwd ?? process.cwd(),
		body,
		args: options.args,
		cache: options.cache,
		phases: meta?.phases ?? [],
		emit: event => events.push(event),
	});
	return { ...outcome, events };
}

function agentResult(text: string, structured: boolean): EvalAgentResult {
	return { text, details: { agent: "default", id: `sub-${text}`, structured } };
}

describe("runWorkflowBody", () => {
	it("injects args, tracks phases and agents, and captures the final expression", async () => {
		const session = makeSession("/tmp");
		const spy = vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, args) => {
			if (name === "__agent__") {
				const prompt = (args as { prompt: string }).prompt;
				return agentResult(`handled:${prompt}`, false);
			}
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const source = `export const meta = {
  name: "fan-out",
  phases: ["collect", "finalize"],
}

const items = args.items
phase("collect")
const results = await pipeline(items, item => agent(\`process \${item}\`, { label: item }))
phase("finalize")
const kept = results.filter(Boolean)
return kept
`;
		const { result, events } = await runBody(session, "wf-run-1", source, { args: { items: ["a", "b", "c"] } });

		expect(result).toEqual(["handled:process a", "handled:process b", "handled:process c"]);
		expect(spy).toHaveBeenCalledTimes(4); // 3 agents + 1 concurrency probe

		const agentEvents = events.filter(e => e.type === "agent-updated") as Array<{ agent: WorkflowAgentRecord }>;
		// 3 agents × (created + progress-updated + completed) events; the records
		// are replaced in place, so the last event per callKey is authoritative.
		const byKey = new Map<string, WorkflowAgentRecord>();
		for (const e of agentEvents) byKey.set(e.agent.callKey, e.agent);
		expect(byKey.size).toBe(3);
		for (const record of byKey.values()) {
			expect(record.status).toBe("completed");
			expect(record.resultText).toContain("handled:");
			expect(record.cached).toBeUndefined();
		}
		// Phase assignment: all agents ran under "collect".
		expect([...byKey.values()].every(a => a.phase === "collect")).toBe(true);

		const phaseEvents = events.filter(e => e.type === "phase-changed");
		expect(phaseEvents.map(e => (e as { phase: string }).phase)).toEqual(["collect", "finalize"]);
	});

	it("resolves a failed agent() call to null and records the failure", async () => {
		const session = makeSession("/tmp");
		const spy = vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, args) => {
			if (name === "__agent__") {
				const prompt = (args as { prompt: string }).prompt;
				if (prompt.includes("boom")) throw new Error("agent exploded");
				return agentResult(`ok:${prompt}`, false);
			}
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const source = `
const results = await pipeline(["good", "boom", "good2"], item => agent(\`\${item}\`))
const kept = results.filter(Boolean)
return kept
`;
		const { result, events } = await runBody(session, "wf-run-2", source);
		expect(result).toEqual(["ok:good", "ok:good2"]);
		expect(spy).toHaveBeenCalledTimes(4); // 3 agents + concurrency; failure did not throw the run

		const agents = events
			.filter(e => e.type === "agent-updated")
			.map(e => (e as { agent: WorkflowAgentRecord }).agent);
		const failed = agents.find(a => a.prompt === "boom");
		expect(failed?.status).toBe("failed");
		expect(failed?.error).toContain("agent exploded");
	});

	it("replays finished agents from the resume cache without calling the bridge", async () => {
		const session = makeSession("/tmp");
		const promptA = "cached-step";
		const promptB = "live-step";
		const cache = new WorkflowAgentCache();
		cache.record(workflowAgentCallKey({ prompt: promptA }), 0, agentResult("cached-output", false));

		const spy = vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, args) => {
			if (name === "__agent__") {
				const prompt = (args as { prompt: string }).prompt;
				expect(prompt).toBe(promptB); // only the non-cached call reaches the bridge
				return agentResult(`live:${prompt}`, false);
			}
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const source = `
const a = await agent("cached-step")
const b = await agent("live-step")
return [a, b]
`;
		const { result, events } = await runBody(session, "wf-run-3", source, { cache });
		expect(result).toEqual(["cached-output", "live:live-step"]);
		expect(spy).toHaveBeenCalledTimes(1); // only the live agent hits the bridge

		const agents = events
			.filter(e => e.type === "agent-updated")
			.map(e => (e as { agent: WorkflowAgentRecord }).agent);
		const cached = agents.find(a => a.prompt === promptA);
		expect(cached?.cached).toBe(true);
		expect(cached?.status).toBe("completed");
		expect(cached?.resultText).toBe("cached-output");
	});

	it("clamps the pool ceiling to 16 when the session is unbounded", async () => {
		const session = makeSession("/tmp");
		vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, _args) => {
			if (name === "__agent__") return agentResult("x", false);
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const source = `
const limit = (await tool.__concurrency__({})).limit
return limit
`;
		const { result } = await runBody(session, "wf-run-4", source);
		expect(result).toBe(16);
	});
});
