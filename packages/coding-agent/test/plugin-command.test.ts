import { describe, expect, it } from "bun:test";
import type { CliConfig } from "@oh-my-tau/pi-utils/cli";
import Plugin from "@oh-my-tau/tau/commands/plugin";

const TEST_CONFIG: CliConfig = {
	bin: "tau",
	version: "0.0.0-test",
	commands: new Map(),
};

describe("Plugin command scope parsing", () => {
	it("rejects invalid scope values", async () => {
		const command = new Plugin(["install", "--scope", "porject"], TEST_CONFIG);
		await expect(command.parse(Plugin)).rejects.toThrow(/Expected --scope to be one of: user, project/);
	});
});
