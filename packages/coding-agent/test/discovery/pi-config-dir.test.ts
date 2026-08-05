import { afterEach, describe, expect, test } from "bun:test";
import * as os from "node:os";
import * as path from "node:path";
import { getAgentDir } from "@oh-my-tau/pi-utils";
import type { LoadContext } from "@oh-my-tau/tau/capability/types";
import { getConfigDirs } from "@oh-my-tau/tau/config";
import { getUserPath } from "@oh-my-tau/tau/discovery/helpers";

describe("TAU_CONFIG_DIR", () => {
	const original = process.env.TAU_CONFIG_DIR;
	afterEach(() => {
		if (original === undefined) {
			delete process.env.TAU_CONFIG_DIR;
		} else {
			process.env.TAU_CONFIG_DIR = original;
		}
	});

	test("getUserPath resolves the native user scope via getAgentDir (profile-aware)", () => {
		const ctx: LoadContext = {
			cwd: "/work/project",
			home: "/home/tester",
			repoRoot: null,
		};
		// Native user config follows the active profile through getAgentDir(), not
		// ctx.home, so it stays in sync with builtin.ts and getMCPConfigPath("user").
		// The old behavior joined ctx.home + ".tau/agent" and leaked the default
		// profile's config into every profile.
		expect(getUserPath(ctx, "native", "commands")).toBe(path.join(getAgentDir(), "commands"));
		expect(getUserPath(ctx, "native", "commands")).not.toContain(ctx.home);
	});

	test("getConfigDirs respects TAU_CONFIG_DIR for user base", () => {
		process.env.TAU_CONFIG_DIR = ".config/tau";
		const result = getConfigDirs("commands", { project: false });
		const expected = path.resolve(path.join(os.homedir(), ".config/tau", "agent", "commands"));
		expect(result[0]).toEqual({ path: expected, source: ".tau", level: "user" });
	});
});
