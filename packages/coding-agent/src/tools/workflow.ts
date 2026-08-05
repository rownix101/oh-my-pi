/**
 * Model-facing `workflow` tool: launches a dynamic workflow script in the
 * background and returns immediately with an `async_launched` receipt. The
 * final report arrives later as a background job result message (async-result
 * delivery), so the session stays responsive while agents work.
 *
 * Mirrors the Claude Code `Workflow` tool contract: `script` | `name` |
 * `scriptPath`, plus `args` (global in the script) and `resumeFromRunId`.
 */
import { type } from "@oh-my-tau/omptype";
import type { AgentTool, AgentToolResult } from "@oh-my-tau/pi-agent-core";
import workflowDescription from "../prompts/tools/workflow.md" with { type: "text" };
import type { WorkflowLaunchResult } from "../workflow/manager";
import { getWorkflowManager } from "../workflow/manager";
import { splitWorkflowSource } from "../workflow/meta";
import { resolveWorkflowByName } from "../workflow/saved";
import type { ToolSession } from ".";
import { truncateForPrompt } from "./approval";
import { resolveEvalBackends } from "./eval-backends";
import type { OutputMeta } from "./output-meta";
import { ToolError } from "./tool-errors";
import { toolResult } from "./tool-result";

const workflowSchema = type({
	"script?": "string",
	"name?": "string>0",
	"scriptPath?": "string>0",
	"args?": "unknown",
	"resumeFromRunId?": "string>0",
	"+": "delete",
});

export type WorkflowToolParams = typeof workflowSchema.infer;

export interface WorkflowToolDetails {
	status: "async_launched";
	taskId?: string;
	runId?: string;
	workflowName?: string;
	summary?: string;
	scriptPath?: string;
	meta?: OutputMeta;
}

const SCRIPT_PREVIEW_LINES = 24;

/** Preview the workflow script for the approval prompt (meta + first lines). */
function scriptPreview(source: string): string {
	const lines = source.split("\n").slice(0, SCRIPT_PREVIEW_LINES);
	if (lines.length < source.split("\n").length) lines.push("…");
	return truncateForPrompt(lines.join("\n"));
}

export class WorkflowTool implements AgentTool<typeof workflowSchema, WorkflowToolDetails> {
	readonly name = "workflow";
	readonly approval = "exec" as const;
	readonly formatApprovalDetails = (args: unknown): string[] => {
		const params = args as Partial<WorkflowToolParams>;
		const source =
			typeof params.script === "string"
				? params.script
				: typeof params.scriptPath === "string"
					? `(script from ${truncateForPrompt(params.scriptPath)})`
					: typeof params.name === "string"
						? `(saved workflow ${truncateForPrompt(params.name)})`
						: undefined;
		if (!source) return ["Workflow: (no script, name, or scriptPath provided)"];
		const meta = typeof params.script === "string" ? splitWorkflowSource(params.script).meta : null;
		const lines: string[] = [];
		if (meta) {
			lines.push(`Workflow: ${truncateForPrompt(meta.name)}`);
			if (meta.description) lines.push(`Description: ${truncateForPrompt(meta.description)}`);
			if (meta.phases?.length) lines.push(`Phases: ${meta.phases.join(" → ")}`);
		}
		if (typeof params.args !== "undefined") {
			lines.push(`Args: ${truncateForPrompt(JSON.stringify(params.args))}`);
		}
		if (typeof params.resumeFromRunId === "string") {
			lines.push(`Resuming from run: ${params.resumeFromRunId}`);
		}
		if (typeof params.script === "string") {
			lines.push(`Script:\n${scriptPreview(params.script)}`);
		}
		return lines;
	};
	readonly label = "Workflow";
	readonly summary = "Run a dynamic workflow script that orchestrates many subagents in the background";
	readonly strict = true;
	readonly loadMode = "essential";
	readonly intent = (args: Partial<WorkflowToolParams>): string | undefined => {
		if (typeof args.name === "string") return `running workflow ${args.name}`;
		if (typeof args.scriptPath === "string") return `running workflow from ${args.scriptPath}`;
		return "running a workflow";
	};

	constructor(private readonly session: ToolSession | null) {}

	get parameters(): typeof workflowSchema {
		return workflowSchema;
	}

	get description(): string {
		return workflowDescription;
	}

	async execute(
		_toolCallId: string,
		params: typeof workflowSchema.infer,
		_signal?: AbortSignal,
	): Promise<AgentToolResult<WorkflowToolDetails>> {
		if (!this.session) {
			throw new ToolError("Workflow tool requires a session");
		}

		const { script, name, scriptPath, args, resumeFromRunId } = params;
		if (script === undefined && name === undefined && scriptPath === undefined) {
			throw new ToolError("workflow requires one of `script`, `name`, or `scriptPath`");
		}
		if (!resolveEvalBackends(this.session).js) {
			throw new ToolError("workflows require the JS eval backend (eval.js is disabled)");
		}

		// Resolve the script source.
		let source: string;
		let sourcePath: string | undefined;
		if (script !== undefined) {
			source = script;
		} else if (scriptPath !== undefined) {
			try {
				source = await Bun.file(scriptPath).text();
			} catch (error) {
				throw new ToolError(
					`cannot read workflow script ${scriptPath}: ${error instanceof Error ? error.message : String(error)}`,
				);
			}
			sourcePath = scriptPath;
		} else {
			const saved = await resolveWorkflowByName(name as string);
			if (!saved) {
				throw new ToolError(`unknown workflow '${name}' — run /workflows to list saved workflows`);
			}
			source = saved.source;
			sourcePath = saved.path;
		}

		// Syntax-check the body before launching so a malformed script fails
		// fast instead of starting a run that errors immediately.
		const split = splitWorkflowSource(source);
		try {
			new Bun.Transpiler({ loader: "js" }).transformSync(split.body);
		} catch (error) {
			throw new ToolError(
				`workflow script failed syntax check: ${error instanceof Error ? error.message : String(error)}`,
			);
		}

		const manager = getWorkflowManager(this.session);
		const result: WorkflowLaunchResult = await manager.launch({
			source,
			scriptPath: sourcePath,
			args,
			resumeFromRunId,
		});
		if (result.error) {
			throw new ToolError(result.error);
		}

		const details: WorkflowToolDetails = {
			status: "async_launched",
			...(result.jobId !== undefined ? { taskId: result.jobId } : {}),
			runId: result.runId,
			workflowName: result.meta.name,
			...(result.meta.description !== undefined ? { summary: result.meta.description } : {}),
			scriptPath: result.scriptPath,
		};
		return toolResult(details)
			.text(
				`Workflow '${result.meta.name}' launched in the background (run ${result.runId}). ` +
					`The final report will arrive as a background job result. Use /workflows to watch progress, pause, or stop it.`,
			)
			.done();
	}
}
