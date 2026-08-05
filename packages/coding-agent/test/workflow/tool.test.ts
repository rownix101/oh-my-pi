import { describe, expect, it } from "bun:test";
import { TempDir } from "@oh-my-tau/pi-utils";
import { Settings } from "../../src/config/settings";
import type { ToolSession } from "../../src/tools";
import { WorkflowTool } from "../../src/tools/workflow";

function makeSession(cwd: string, options: { asyncEnabled?: boolean; evalJs?: boolean } = {}): ToolSession {
	return {
		cwd,
		hasUI: false,
		settings: Settings.isolated({
			"async.enabled": options.asyncEnabled ?? true,
			"eval.js": options.evalJs ?? true,
			"task.isolation.mode": "none",
		}),
		taskDepth: 0,
		enableLsp: true,
		getSessionFile: () => null,
		getSessionSpawns: () => "*",
		getActiveModelString: () => "p/active",
		getModelString: () => "p/fallback",
		getArtifactsDir: () => null,
		getSessionId: () => "tool-test-session",
		getEvalSessionId: () => "tool-test-eval-session",
	} as ToolSession;
}

describe("WorkflowTool validation", () => {
	it("requires one of script/name/scriptPath", async () => {
		const tool = new WorkflowTool(makeSession("/tmp"));
		await expect(tool.execute("t1", {})).rejects.toThrow("workflow requires one of");
	});

	it("rejects a script that fails the syntax check before launching", async () => {
		const tool = new WorkflowTool(makeSession("/tmp"));
		const broken = `export const meta = { name: "broken" }\nconst = syntax error\n`;
		await expect(tool.execute("t2", { script: broken })).rejects.toThrow("failed syntax check");
	});

	it("rejects when the JS eval backend is disabled", async () => {
		const tool = new WorkflowTool(makeSession("/tmp", { evalJs: false }));
		await expect(tool.execute("t3", { script: "return 1" })).rejects.toThrow("eval.js is disabled");
	});

	it("rejects when background jobs are unavailable", async () => {
		const tool = new WorkflowTool(makeSession("/tmp", { asyncEnabled: false }));
		await expect(tool.execute("t4", { script: "return 1" })).rejects.toThrow("background jobs");
	});

	it("reads a script from scriptPath", async () => {
		using tmp = TempDir.createSync();
		const path = `${tmp.path()}/wf.js`;
		await Bun.write(path, `export const meta = { name: "from-disk" }\nreturn 1\n`);
		const tool = new WorkflowTool(makeSession(tmp.path(), { asyncEnabled: false }));
		// async disabled → the launch fails with the jobs error, proving the
		// script was read and passed the syntax check (no "cannot read" error).
		await expect(tool.execute("t5", { scriptPath: path })).rejects.toThrow("background jobs");
	});

	it("reports a missing scriptPath clearly", async () => {
		const tool = new WorkflowTool(makeSession("/tmp", { asyncEnabled: false }));
		await expect(tool.execute("t6", { scriptPath: "/nonexistent/wf.js" })).rejects.toThrow(
			"cannot read workflow script",
		);
	});
});
