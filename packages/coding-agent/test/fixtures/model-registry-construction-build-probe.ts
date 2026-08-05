import { spyOn } from "bun:test";
import * as path from "node:path";
import * as buildModule from "@oh-my-tau/pi-catalog/build";
import { TempDir } from "@oh-my-tau/pi-utils";
import { ModelRegistry } from "@oh-my-tau/tau/config/model-registry";
import { AuthStorage } from "@oh-my-tau/tau/session/auth-storage";

const tempDir = TempDir.createSync("@model-registry-lazy-probe-");
const authStorage = await AuthStorage.create(path.join(tempDir.path(), "auth.db"));
const buildSpy = spyOn(buildModule, "buildModel");
try {
	new ModelRegistry(authStorage, path.join(tempDir.path(), "models.yml"));
	process.stdout.write(JSON.stringify({ buildCalls: buildSpy.mock.calls.length }));
} finally {
	buildSpy.mockRestore();
	authStorage.close();
	await tempDir.remove().catch(() => {});
}
