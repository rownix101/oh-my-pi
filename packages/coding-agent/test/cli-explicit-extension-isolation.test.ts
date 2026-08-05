import { afterEach, beforeEach, expect, test } from "bun:test";
import { AuthStorage } from "@oh-my-tau/pi-ai";
import { TempDir } from "@oh-my-tau/pi-utils";
import { parseArgs } from "@oh-my-tau/tau/cli/args";
import { ModelRegistry } from "@oh-my-tau/tau/config/model-registry";
import { Settings } from "@oh-my-tau/tau/config/settings";
import { buildSessionOptions } from "@oh-my-tau/tau/main";
import { SessionManager } from "@oh-my-tau/tau/session/session-manager";

let tempDir: TempDir;
let authStorage: AuthStorage;

beforeEach(async () => {
	tempDir = await TempDir.create("@cli-explicit-extension-isolation-");
	authStorage = await AuthStorage.create(tempDir.join("auth.db"));
});

afterEach(async () => {
	authStorage.close();
	await tempDir.remove();
});

test("buildSessionOptions retains explicit extensions and hooks under --no-extensions", async () => {
	const extensionPath = tempDir.join("extension-package");
	const hookPath = tempDir.join("hook.ts");
	const parsed = parseArgs(["--no-extensions", "--extension", extensionPath, "--hook", hookPath]);
	const settings = Settings.isolated();
	const modelRegistry = new ModelRegistry(authStorage, tempDir.join("models.yml"));

	const options = await buildSessionOptions(parsed, [], SessionManager.inMemory(), modelRegistry, settings);

	expect(options.disableExtensionDiscovery).toBe(true);
	expect(options.additionalExtensionPaths).toEqual([extensionPath, hookPath]);
});
