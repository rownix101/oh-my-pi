import { afterEach, beforeEach, describe, expect, it, vi } from "bun:test";
import * as path from "node:path";
import { TempDir } from "@oh-my-tau/pi-utils";
import { AsyncJobManager } from "../../src/async/job-manager";
import { Settings } from "../../src/config/settings";
import type { EvalAgentResult } from "../../src/eval/agent-bridge";
import { disposeAllVmContexts, setJsEvalWorkerThreadForTests } from "../../src/eval/js/context-manager";
import * as toolBridge from "../../src/eval/js/tool-bridge";
import { getWorkflowManager } from "../../src/workflow/manager";
import type { WorkflowSession } from "../../src/workflow/types";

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

function makeSession(cwd: string, jobManager: AsyncJobManager): WorkflowSession {
	return {
		cwd,
		asyncJobManager: jobManager,
		settings: Settings.isolated({
			"async.enabled": true,
			"task.isolation.mode": "none",
			"task.enableLsp": true,
		}),
		getArtifactsDir: () => null,
		getSessionId: () => "manager-test-session",
		getEvalKernelOwnerId: () => "manager-test-owner",
		getAgentId: () => "manager-test-agent",
	};
}

async function waitFor(predicate: () => boolean, ms = 10_000): Promise<void> {
	const deadline = Date.now() + ms;
	while (Date.now() < deadline) {
		if (predicate()) return;
		await Bun.sleep(25);
	}
	throw new Error("condition not met within timeout");
}

function agentResult(text: string): EvalAgentResult {
	return { text, details: { agent: "default", id: `sub-${text}`, structured: false } };
}

describe("WorkflowManager end to end", () => {
	it("launches a background run, delivers the report, persists state, and resumes from cache", async () => {
		using tmp = TempDir.createSync();
		const jobManager = new AsyncJobManager({ maxRunningJobs: 5 });
		const deliveries: string[] = [];
		jobManager.registerDeliverySink("manager-test-agent", (_jobId, text) => {
			deliveries.push(text);
		});
		const session = makeSession(tmp.path(), jobManager);

		let agentCalls = 0;
		vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, args) => {
			if (name === "__agent__") {
				agentCalls++;
				const prompt = (args as { prompt: string }).prompt;
				return agentResult(`result-of:${prompt}`);
			}
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const manager = getWorkflowManager(session);
		const source = `export const meta = {
  name: "e2e",
  description: "end-to-end probe",
}

const a = await agent("first-step")
const b = await agent("second-step")
return \`report: \${a} | \${b}\`
`;
		const launch = await manager.launch({ source });
		expect(launch.error).toBeUndefined();
		expect(launch.runId).toMatch(/^wf-/);
		expect(launch.jobId).toBeDefined();

		await waitFor(() => manager.getRun(launch.runId)?.status === "completed");
		const run = manager.getRun(launch.runId)!;
		expect(run.status).toBe("completed");
		expect(run.finalResult).toBe("report: result-of:first-step | result-of:second-step");
		expect(run.agents).toHaveLength(2);
		expect(run.tokenTotal).toBe(0);
		expect(agentCalls).toBe(2);

		// The report reaches the delivery sink via the async job.
		await jobManager.drainDeliveries({ filter: { ownerId: "manager-test-agent" } });
		expect(deliveries).toHaveLength(1);
		expect(deliveries[0]).toContain("report: result-of:first-step | result-of:second-step");
		expect(deliveries[0]).toContain("Workflow e2e completed");

		// Run state persists: script + snapshot under the session artifacts root.
		expect(await Bun.file(run.scriptPath).text()).toContain('name: "e2e"');
		const runDir = path.dirname(run.scriptPath);
		expect(await Bun.file(path.join(runDir, "run.json")).exists()).toBe(true);
		expect(await Bun.file(path.join(runDir, "cache.json")).exists()).toBe(true);

		// Resume: the completed agents replay from cache, no new bridge calls.
		const resume = await manager.resume(run.runId);
		expect(resume.error).toBeUndefined();
		await waitFor(() => manager.getRun(resume.runId)?.status === "completed");
		const resumed = manager.getRun(resume.runId)!;
		expect(resumed.resumedFrom).toBe(run.runId);
		expect(resumed.finalResult).toBe("report: result-of:first-step | result-of:second-step");
		expect(resumed.agents.every(a => a.cached === true)).toBe(true);
		expect(agentCalls).toBe(2); // no new live agent calls

		await jobManager.dispose({ timeoutMs: 2_000 });
	});

	it("marks a run failed and records the error when the script throws", async () => {
		using tmp = TempDir.createSync();
		const jobManager = new AsyncJobManager({ maxRunningJobs: 5 });
		jobManager.registerDeliverySink("manager-test-agent", () => undefined);
		const session = makeSession(tmp.path(), jobManager);
		vi.spyOn(toolBridge, "callSessionTool").mockImplementation(async (name, _args) => {
			if (name === "__agent__") return agentResult("x");
			if (name === "__concurrency__") return { limit: 0 };
			return { text: "unused" };
		});

		const manager = getWorkflowManager(session);
		const launch = await manager.launch({
			source: `export const meta = { name: "boom" }\nthrow new Error("script exploded")\n`,
		});
		expect(launch.error).toBeUndefined();
		await waitFor(() => manager.getRun(launch.runId)?.status === "failed");
		const run = manager.getRun(launch.runId)!;
		expect(run.error).toContain("script exploded");
		await jobManager.dispose({ timeoutMs: 2_000 });
	});
});
