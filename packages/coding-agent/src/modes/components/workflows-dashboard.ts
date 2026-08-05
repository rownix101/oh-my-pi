/**
 * Workflows dashboard — the `/workflows` view.
 *
 * A fullscreen navigator over workflow runs for the current session:
 *
 *   runs → phases → agents → agent detail
 *
 * Each phase row shows agent count, token total, and elapsed time; drilling
 * into an agent shows its prompt, status, tool activity, and result. The
 * footer keys follow the Claude Code workflow view: Enter/→ drill in, Esc/←
 * back out, ↑/↓ or j/k move, f filter agents by status, p pause/resume the
 * run, x stop the run, r restart a failed agent, s save the run's script as a
 * reusable command.
 */
import { type Component, matchesKey, replaceTabs, ScrollView, truncateToWidth } from "@oh-my-tau/pi-tui";
import { formatDuration } from "@oh-my-tau/pi-utils";
import { shortenPath } from "../../tools/render-utils";
import { getWorkflowManager, type WorkflowManager } from "../../workflow/manager";
import { saveWorkflowFile } from "../../workflow/saved";
import type {
	WorkflowAgentRecord,
	WorkflowAgentStatus,
	WorkflowRun,
	WorkflowRunStatus,
	WorkflowSession,
} from "../../workflow/types";
import { theme } from "../theme/theme";

type Filter = "all" | WorkflowAgentStatus;

const FILTER_ORDER: Filter[] = ["all", "running", "completed", "failed", "stopped"];

function statusBadge(status: WorkflowRunStatus | WorkflowAgentStatus): string {
	switch (status) {
		case "running":
			return theme.fg("accent", "● running");
		case "completed":
			return theme.fg("success", "✓ completed");
		case "failed":
			return theme.fg("error", "✗ failed");
		case "stopped":
			return theme.fg("warning", "■ stopped");
		case "paused":
			return theme.fg("warning", "❚❚ paused");
	}
}

function runSummary(run: WorkflowRun): string {
	const elapsed = run.startedAt !== undefined ? Math.max(0, (run.endedAt ?? Date.now()) - run.startedAt) : 0;
	const agents = run.agents.filter(a => a.status !== "running").length;
	const parts = [
		`${agents} agent${agents === 1 ? "" : "s"}`,
		formatDuration(elapsed),
		`${run.tokenTotal.toLocaleString()} tokens`,
	];
	if (run.resumedFrom) parts.push(`resumed from ${run.resumedFrom}`);
	return parts.join(" · ");
}

function agentRowText(agent: WorkflowAgentRecord): string {
	const label = agent.label ?? agent.agent ?? agent.prompt.split("\n")[0];
	const parts: string[] = [];
	if (agent.cached) parts.push(theme.fg("dim", "(cached)"));
	if (agent.status === "running") {
		const activity = agent.currentTool ? ` · ${agent.currentTool}` : agent.lastIntent ? ` · ${agent.lastIntent}` : "";
		parts.push(theme.fg("dim", activity));
	}
	if (agent.tokens !== undefined) parts.push(theme.fg("dim", `${agent.tokens.toLocaleString()} tok`));
	if (agent.durationMs !== undefined) parts.push(theme.fg("dim", formatDuration(agent.durationMs)));
	return `${statusBadge(agent.status)} ${truncateToWidth(replaceTabs(label), 60)}${parts.length ? ` ${parts.join(" ")}` : ""}`;
}

export class WorkflowsDashboard implements Component {
	onClose?: () => void;
	onRequestRender?: () => void;

	readonly #manager: WorkflowManager;
	#runs: WorkflowRun[] = [];
	#level: "runs" | "phases" | "agents" | "agent" = "runs";
	#selectedRun = 0;
	#selectedPhase = 0;
	#selectedAgent = 0;
	#filter: Filter = "all";
	#scrollOffset = 0;
	#notice: string | undefined;
	#unsubscribe: () => void;

	private constructor(session: WorkflowSession) {
		this.#manager = getWorkflowManager(session);
		this.#unsubscribe = this.#manager.subscribe(() => {
			void this.#refresh();
			this.onRequestRender?.();
		});
	}

	static async create(session: WorkflowSession): Promise<WorkflowsDashboard> {
		const dashboard = new WorkflowsDashboard(session);
		await dashboard.#refresh();
		return dashboard;
	}

	async #refresh(): Promise<void> {
		this.#runs = await this.#manager.listRuns();
		this.#clampSelection();
	}

	#currentRun(): WorkflowRun | undefined {
		return this.#runs[this.#selectedRun];
	}

	#currentPhaseAgents(): WorkflowAgentRecord[] {
		const run = this.#currentRun();
		if (!run) return [];
		const phase = run.phases[this.#selectedPhase]?.name;
		if (phase === undefined) return [];
		const agents = run.agents.filter(a => a.phase === phase);
		return this.#filter === "all" ? agents : agents.filter(a => a.status === this.#filter);
	}

	#clampSelection(): void {
		if (this.#selectedRun >= this.#runs.length) this.#selectedRun = Math.max(0, this.#runs.length - 1);
		const run = this.#currentRun();
		if (run && this.#selectedPhase >= run.phases.length) this.#selectedPhase = Math.max(0, run.phases.length - 1);
		if (run && this.#selectedAgent >= this.#currentPhaseAgents().length) {
			this.#selectedAgent = Math.max(0, this.#currentPhaseAgents().length - 1);
		}
	}

	render(width: number): readonly string[] {
		const lines: string[] = [];
		const header = `${theme.fg("accent", "Workflows")} ${theme.fg("dim", `(${this.#runs.length} run${this.#runs.length === 1 ? "" : "s"})`)}`;
		lines.push(header);
		lines.push(theme.fg("dim", "─".repeat(Math.max(0, width - 2))));

		switch (this.#level) {
			case "runs":
				this.#renderRuns(lines, width);
				break;
			case "phases":
				this.#renderPhases(lines, width);
				break;
			case "agents":
				this.#renderAgents(lines, width);
				break;
			case "agent":
				this.#renderAgentDetail(lines, width);
				break;
		}

		if (this.#notice) {
			lines.push(theme.fg("warning", replaceTabs(this.#notice)));
		}
		lines.push("");
		lines.push(theme.fg("dim", this.#footer()));
		return lines;
	}

	#renderRuns(lines: string[], width: number): void {
		if (this.#runs.length === 0) {
			lines.push(theme.fg("muted", "  No workflow runs in this session."));
			lines.push(
				theme.fg("dim", '  Ask the agent to run a workflow ("use a workflow to …"), or run a saved one by name.'),
			);
			return;
		}
		for (let i = 0; i < this.#runs.length; i++) {
			const run = this.#runs[i];
			const selected = i === this.#selectedRun;
			const line = ` ${statusBadge(run.status)} ${replaceTabs(run.name)} ${theme.fg("dim", `— ${runSummary(run)}`)}`;
			lines.push(
				selected
					? theme.bg("selectedBg", theme.bold(theme.fg("accent", truncateToWidth(line, width))))
					: truncateToWidth(line, width),
			);
		}
	}

	#renderPhases(lines: string[], width: number): void {
		const run = this.#currentRun();
		if (!run) return;
		lines.push(theme.fg("accent", ` ${run.name}`) + theme.fg("dim", `  ${runSummary(run)}`));
		if (run.description) lines.push(theme.fg("dim", ` ${replaceTabs(run.description)}`));
		lines.push("");
		for (let i = 0; i < run.phases.length; i++) {
			const phase = run.phases[i];
			const agents = run.agents.filter(a => a.phase === phase.name);
			const finished = agents.filter(a => a.status !== "running").length;
			const tokens = agents.reduce((sum, a) => sum + (a.tokens ?? 0), 0);
			const line = ` ${phase.name === run.currentPhase && run.status === "running" ? theme.fg("accent", "→") : " "} ${replaceTabs(phase.name)} ${theme.fg("dim", `— ${finished}/${agents.length} agents · ${tokens.toLocaleString()} tokens`)}`;
			lines.push(
				i === this.#selectedPhase
					? theme.bg("selectedBg", theme.bold(theme.fg("accent", truncateToWidth(line, width))))
					: truncateToWidth(line, width),
			);
		}
	}

	#renderAgents(lines: string[], width: number): void {
		const run = this.#currentRun();
		if (!run) return;
		const phase = run.phases[this.#selectedPhase]?.name;
		lines.push(
			theme.fg("accent", ` ${run.name}`) +
				theme.fg("dim", ` / ${phase ?? "?"}`) +
				theme.fg("dim", `  [filter: ${this.#filter}]`),
		);
		lines.push("");
		const agents = this.#currentPhaseAgents();
		if (agents.length === 0) {
			lines.push(theme.fg("muted", "  No agents in this phase."));
			return;
		}
		const overflow = agents.length > (process.stdout.rows ?? 40) - 8;
		const rowWidth = Math.max(0, width - (overflow ? 1 : 0));
		const rows = agents.map((agent, i) => {
			const selected = i === this.#selectedAgent;
			const line = ` ${agentRowText(agent)}`;
			return selected
				? theme.bg("selectedBg", theme.bold(theme.fg("accent", truncateToWidth(line, rowWidth))))
				: truncateToWidth(line, rowWidth);
		});
		const sv = new ScrollView(rows, {
			height: rows.length,
			scrollbar: "auto",
			totalRows: agents.length,
			theme: { track: t => theme.fg("muted", t), thumb: t => theme.fg("accent", t) },
		});
		sv.setScrollOffset(this.#scrollOffset);
		lines.push(...sv.render(width));
	}

	#renderAgentDetail(lines: string[], width: number): void {
		const run = this.#currentRun();
		const agents = this.#currentPhaseAgents();
		const agent = agents[this.#selectedAgent];
		if (!run || !agent) return;
		lines.push(theme.fg("accent", ` ${run.name}`) + theme.fg("dim", ` / ${agent.phase}`));
		lines.push("");
		lines.push(
			`${statusBadge(agent.status)}${agent.cached ? theme.fg("dim", " (cached)") : ""}${agent.model ? theme.fg("dim", `  ${agent.model}`) : ""}`,
		);
		lines.push("");
		lines.push(theme.fg("dim", " Prompt:"));
		for (const line of replaceTabs(agent.prompt).split("\n")) {
			lines.push(truncateToWidth(`  ${line}`, width));
		}
		if (agent.lastIntent) {
			lines.push("");
			lines.push(theme.fg("dim", " Latest intent:"));
			lines.push(truncateToWidth(`  ${replaceTabs(agent.lastIntent)}`, width));
		}
		const meta: string[] = [];
		if (agent.subagentId) meta.push(`id ${agent.subagentId}`);
		if (agent.tokens !== undefined) meta.push(`${agent.tokens.toLocaleString()} tokens`);
		if (agent.cost !== undefined && agent.cost > 0) meta.push(`$${agent.cost.toFixed(4)}`);
		if (agent.durationMs !== undefined) meta.push(formatDuration(agent.durationMs));
		if (agent.toolCount !== undefined) meta.push(`${agent.toolCount} tool calls`);
		if (meta.length > 0) {
			lines.push("");
			lines.push(theme.fg("dim", meta.join(" · ")));
		}
		if (agent.error) {
			lines.push("");
			lines.push(theme.fg("error", " Error:"));
			for (const line of replaceTabs(agent.error).split("\n")) {
				lines.push(truncateToWidth(`  ${line}`, width));
			}
		}
		if (agent.resultText !== undefined) {
			lines.push("");
			lines.push(theme.fg("dim", " Result:"));
			for (const line of replaceTabs(agent.resultText).split("\n")) {
				lines.push(truncateToWidth(`  ${line}`, width));
			}
		}
	}

	#footer(): string {
		switch (this.#level) {
			case "runs":
				return " ↑/↓: select  Enter: open  p: pause/resume  x: stop  s: save as command  q/Esc: close";
			case "phases":
				return " ↑/↓: select  Enter: agents  ←/Esc: back  x: stop run  s: save as command";
			case "agents":
				return " ↑/↓: select  Enter: details  f: filter  r: restart agent  ←/Esc: back  x: stop run";
			case "agent":
				return " ↑/↓: scroll  ←/Esc: back  x: stop run";
		}
	}

	handleInput(data: string): void {
		if (matchesKey(data, "escape") || matchesKey(data, "esc") || data === "q") {
			if (this.#level === "runs") {
				this.onClose?.();
				return;
			}
			this.#level = "runs";
			this.#scrollOffset = 0;
			this.onRequestRender?.();
			return;
		}
		if (data === "enter" || matchesKey(data, "right")) {
			if (this.#level === "runs") {
				if (this.#currentRun()) {
					this.#level = "phases";
					this.#selectedPhase = 0;
				}
			} else if (this.#level === "phases") {
				this.#level = "agents";
				this.#selectedAgent = 0;
				this.#scrollOffset = 0;
			} else if (this.#level === "agents") {
				this.#level = "agent";
			}
			this.onRequestRender?.();
			return;
		}
		if (matchesKey(data, "left")) {
			if (this.#level === "runs") return;
			this.#level = this.#level === "agent" ? "agents" : this.#level === "agents" ? "phases" : "runs";
			this.#scrollOffset = 0;
			this.onRequestRender?.();
			return;
		}
		if (matchesKey(data, "up") || data === "k") {
			this.#move(-1);
			return;
		}
		if (matchesKey(data, "down") || data === "j") {
			this.#move(1);
			return;
		}
		if (data === "f" && this.#level === "agents") {
			this.#filter = FILTER_ORDER[(FILTER_ORDER.indexOf(this.#filter) + 1) % FILTER_ORDER.length];
			this.#selectedAgent = 0;
			this.onRequestRender?.();
			return;
		}
		if (data === "p") {
			void this.#togglePause();
			return;
		}
		if (data === "x") {
			void this.#stopRun();
			return;
		}
		if (data === "r" && this.#level === "agents") {
			void this.#restartAgent();
			return;
		}
		if (data === "s") {
			void this.#saveScript();
			return;
		}
	}

	#move(delta: number): void {
		const run = this.#currentRun();
		if (this.#level === "runs") {
			this.#selectedRun = Math.min(Math.max(0, this.#selectedRun + delta), Math.max(0, this.#runs.length - 1));
		} else if (this.#level === "phases" && run) {
			this.#selectedPhase = Math.min(Math.max(0, this.#selectedPhase + delta), Math.max(0, run.phases.length - 1));
		} else if (this.#level === "agents") {
			const agents = this.#currentPhaseAgents();
			this.#selectedAgent = Math.min(Math.max(0, this.#selectedAgent + delta), Math.max(0, agents.length - 1));
			if (this.#selectedAgent >= (process.stdout.rows ?? 40) - 8) {
				this.#scrollOffset = Math.max(0, this.#selectedAgent - ((process.stdout.rows ?? 40) - 9));
			}
		}
		this.onRequestRender?.();
	}

	async #togglePause(): Promise<void> {
		const run = this.#currentRun();
		if (!run) return;
		this.#notice = undefined;
		if (run.status === "running") {
			await this.#manager.pause(run.runId);
		} else if (run.status === "paused" || run.status === "stopped" || run.status === "failed") {
			const resumed = await this.#manager.resume(run.runId);
			if (resumed.error) {
				this.#notice = resumed.error;
			} else {
				this.#selectedRun = 0;
				this.#level = "runs";
			}
		}
		await this.#refresh();
		this.onRequestRender?.();
	}

	async #stopRun(): Promise<void> {
		const run = this.#currentRun();
		if (!run) return;
		await this.#manager.stop(run.runId);
		await this.#refresh();
		this.onRequestRender?.();
	}

	async #restartAgent(): Promise<void> {
		const run = this.#currentRun();
		const agent = this.#currentPhaseAgents()[this.#selectedAgent];
		if (!run || !agent || agent.status !== "failed") return;
		this.#notice = undefined;
		await this.#manager.restartAgent(run.runId, agent.callKey);
		if (
			run.status === "failed" ||
			run.status === "stopped" ||
			run.status === "paused" ||
			run.status === "completed"
		) {
			const resumed = await this.#manager.resume(run.runId);
			if (resumed.error) {
				this.#notice = resumed.error;
			} else {
				this.#level = "runs";
				this.#selectedRun = 0;
			}
		}
		await this.#refresh();
		this.onRequestRender?.();
	}

	async #saveScript(): Promise<void> {
		const run = this.#currentRun();
		if (!run) return;
		try {
			const source = await Bun.file(run.scriptPath).text();
			const result = await saveWorkflowFile({ name: run.name, source, scope: "project" });
			this.#notice = result.error
				? `save failed: ${result.error}`
				: `saved ${shortenPath(result.path ?? "")} — run it with /${run.name}`;
		} catch (error) {
			this.#notice = `save failed: ${error instanceof Error ? error.message : String(error)}`;
		}
		this.onRequestRender?.();
	}

	invalidate(): void {}

	dispose(): void {
		this.#unsubscribe();
	}
}
