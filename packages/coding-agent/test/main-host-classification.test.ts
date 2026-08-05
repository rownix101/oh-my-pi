import { expect, it } from "bun:test";
import { getDbBusyTimeoutMs, setInteractiveHost } from "@oh-my-tau/pi-utils";
import { parseArgs } from "@oh-my-tau/tau/cli/args";
import { runRootCommand } from "@oh-my-tau/tau/main";

it("classifies an interactive host before opening auth storage", async () => {
	const previous = setInteractiveHost(false);
	const stop = new Error("stop after auth classification");
	let observedTimeout: number | undefined;
	const parsed = parseArgs([]);
	parsed.noExtensions = true;

	try {
		await expect(
			runRootCommand(parsed, [], {
				discoverAuthStorage: async () => {
					observedTimeout = getDbBusyTimeoutMs();
					throw stop;
				},
			}),
		).rejects.toBe(stop);
	} finally {
		setInteractiveHost(previous);
	}

	expect(observedTimeout).toBe(5000);
});
