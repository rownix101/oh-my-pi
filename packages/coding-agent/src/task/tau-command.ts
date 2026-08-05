import process from "node:process";

import { $env } from "@oh-my-tau/pi-utils";

interface TauCommand {
	cmd: string;
	args: string[];
	shell: boolean;
}

const DEFAULT_CMD = process.platform === "win32" ? "tau.cmd" : "tau";
const DEFAULT_SHELL = process.platform === "win32";

export function resolveTauCommand(): TauCommand {
	const envCmd = $env.TAU_SUBPROCESS_CMD;
	if (envCmd?.trim()) {
		return { cmd: envCmd, args: [], shell: DEFAULT_SHELL };
	}

	const entry = process.argv[1];
	if (entry && (entry.endsWith(".ts") || entry.endsWith(".js"))) {
		return { cmd: process.execPath, args: [entry], shell: false };
	}

	return { cmd: DEFAULT_CMD, args: [], shell: DEFAULT_SHELL };
}
