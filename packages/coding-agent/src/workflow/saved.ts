/**
 * Saved workflow files: discovery, loading, and saving.
 *
 * Locations follow the repo's config-dir convention (`getConfigDirs`):
 *   - project: `<cwd>/.tau/workflows/<name>.js` — shared via the repo
 *   - user:    `~/.tau/agent/workflows/<name>.js` — personal, every project
 * Project entries win over user entries on a name clash (Claude Code rule).
 * Saving refuses to write through symlinks: the project location checks the
 * `.tau`, `.tau/workflows`, and target path; the user location checks only the
 * target file (so dotfiles-managed `~/.tau` still works).
 */
import * as fs from "node:fs";
import * as fsPromises from "node:fs/promises";
import * as path from "node:path";
import { getProjectDir } from "@oh-my-tau/pi-utils";
import { getConfigDirs } from "../config";
import { resolveBundledWorkflow } from "./bundled";
import { splitWorkflowSource } from "./meta";
import type { WorkflowMeta } from "./types";

export type WorkflowScope = "project" | "user";

export interface SavedWorkflow {
	name: string;
	path: string;
	source: string;
	meta: WorkflowMeta | null;
	level: WorkflowScope;
}

/** Project + user workflow directories, highest priority first (project wins). */
export function workflowDirs(cwd: string = getProjectDir()): string[] {
	const entries = getConfigDirs("workflows", { cwd, existingOnly: true });
	// Project before user, closest-first.
	return entries
		.filter(e => e.level === "project")
		.map(e => e.path)
		.concat(entries.filter(e => e.level === "user").map(e => e.path));
}

function isSymlink(p: string): boolean {
	try {
		return fs.lstatSync(p).isSymbolicLink();
	} catch {
		return false;
	}
}

/** Load all saved workflows, project first. */
export async function listSavedWorkflows(cwd: string = getProjectDir()): Promise<SavedWorkflow[]> {
	const results: SavedWorkflow[] = [];
	const seen = new Set<string>();
	for (const dir of workflowDirs(cwd)) {
		let names: string[];
		try {
			names = await fsPromises.readdir(dir);
		} catch {
			continue;
		}
		for (const name of names) {
			if (!name.endsWith(".js")) continue;
			const workflowName = name.slice(0, -3);
			if (seen.has(workflowName)) continue;
			seen.add(workflowName);
			const filePath = path.join(dir, name);
			try {
				const source = await Bun.file(filePath).text();
				const meta = splitWorkflowSource(source).meta;
				results.push({
					name: workflowName,
					path: filePath,
					source,
					meta,
					level: dir.startsWith(getProjectDir()) ? "project" : "user",
				});
			} catch {
				// Unreadable workflow files are skipped, not fatal.
			}
		}
	}
	return results;
}

/** Resolve a workflow by name: bundled, then project, then user. */
export async function resolveWorkflowByName(
	name: string,
	cwd: string = getProjectDir(),
): Promise<SavedWorkflow | null> {
	const bundled = resolveBundledWorkflow(name);
	if (bundled) {
		return { name, path: `bundled:${name}`, source: bundled.source, meta: bundled.meta, level: "user" };
	}
	for (const workflow of await listSavedWorkflows(cwd)) {
		if (workflow.name === name) return workflow;
	}
	return null;
}

export interface SaveWorkflowOptions {
	name: string;
	source: string;
	scope: WorkflowScope;
	cwd?: string;
}

export interface SaveWorkflowResult {
	path?: string;
	error?: string;
}

/**
 * Write a workflow script. `scope: "project"` targets `<cwd>/.tau/workflows/`,
 * `"user"` the personal workflows dir. Refuses symlinked targets.
 */
export async function saveWorkflowFile(options: SaveWorkflowOptions): Promise<SaveWorkflowResult> {
	const { name, source, scope } = options;
	const cwd = options.cwd ?? getProjectDir();
	const dirs = getConfigDirs("workflows", { cwd });
	const dir =
		scope === "project" ? dirs.find(e => e.level === "project")?.path : dirs.find(e => e.level === "user")?.path;
	if (!dir) {
		return { error: "no workflow directory available" };
	}
	const target = path.join(dir, `${name}.js`);

	// Symlink guards (Claude Code contract).
	if (scope === "project") {
		const dotTau = path.join(cwd, ".tau");
		if (isSymlink(dotTau)) return { error: `refusing to write through symlink: ${dotTau}` };
		if (isSymlink(path.join(dotTau, "workflows"))) {
			return { error: `refusing to write through symlink: ${path.join(dotTau, "workflows")}` };
		}
	}
	if (isSymlink(target)) return { error: `refusing to overwrite symlink: ${target}` };

	try {
		await fsPromises.mkdir(dir, { recursive: true });
		await fsPromises.writeFile(target, source, "utf8");
		return { path: target };
	} catch (error) {
		return { error: error instanceof Error ? error.message : String(error) };
	}
}
