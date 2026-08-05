import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { removeWithRetries } from "@oh-my-tau/pi-utils";
import { type MCPServer, mcpCapability } from "@oh-my-tau/tau/capability/mcp";
import { loadCapability } from "@oh-my-tau/tau/discovery";

async function loadStandaloneMcpConfig(cwd: string): Promise<MCPServer[]> {
	const result = await loadCapability<MCPServer>(mcpCapability.id, {
		cwd,
		providers: ["mcp-json"],
	});
	return result.items;
}

function envPlaceholder(name: string): string {
	return `\${${name}}`;
}

describe("standalone mcp.json oauth env expansion", () => {
	let tempDir = "";
	const originalEnv = {
		TAU_OAUTH_TOKEN_URL: process.env.TAU_OAUTH_TOKEN_URL,
		TAU_OAUTH_CLIENT_ID: process.env.TAU_OAUTH_CLIENT_ID,
		TAU_OAUTH_CLIENT_SECRET: process.env.TAU_OAUTH_CLIENT_SECRET,
		TAU_OAUTH_REDIRECT_URI: process.env.TAU_OAUTH_REDIRECT_URI,
		TAU_OAUTH_CALLBACK_PATH: process.env.TAU_OAUTH_CALLBACK_PATH,
		TAU_MCP_HEADER: process.env.TAU_MCP_HEADER,
		TAU_MCP_URL: process.env.TAU_MCP_URL,
		TAU_MCP_ENV: process.env.TAU_MCP_ENV,
	};

	beforeEach(async () => {
		tempDir = await fs.mkdtemp(path.join(os.tmpdir(), "tau-mcp-json-"));
		process.env.TAU_OAUTH_TOKEN_URL = "https://provider.example/token";
		process.env.TAU_OAUTH_CLIENT_ID = "oauth-client-id";
		process.env.TAU_OAUTH_CLIENT_SECRET = "oauth-client-secret";
		process.env.TAU_OAUTH_REDIRECT_URI = "https://public.example/oauth/callback";
		process.env.TAU_OAUTH_CALLBACK_PATH = "/oauth/callback";
		process.env.TAU_MCP_HEADER = "Bearer test-token";
		process.env.TAU_MCP_URL = "https://mcp.example.com";
		process.env.TAU_MCP_ENV = "env-value";
	});

	afterEach(async () => {
		await removeWithRetries(tempDir);
		for (const [key, value] of Object.entries(originalEnv)) {
			if (value === undefined) {
				delete process.env[key];
			} else {
				process.env[key] = value;
			}
		}
	});

	test("expands standalone auth and oauth fields alongside existing env-expanded fields", async () => {
		await fs.writeFile(
			path.join(tempDir, "mcp.json"),
			JSON.stringify({
				mcpServers: {
					figma: {
						url: `${envPlaceholder("TAU_MCP_URL")}/mcp`,
						headers: { Authorization: envPlaceholder("TAU_MCP_HEADER") },
						env: { MCP_VALUE: envPlaceholder("TAU_MCP_ENV") },
						auth: {
							type: "oauth",
							tokenUrl: envPlaceholder("TAU_OAUTH_TOKEN_URL"),
							clientId: envPlaceholder("TAU_OAUTH_CLIENT_ID"),
							clientSecret: envPlaceholder("TAU_OAUTH_CLIENT_SECRET"),
						},
						oauth: {
							clientId: envPlaceholder("TAU_OAUTH_CLIENT_ID"),
							clientSecret: envPlaceholder("TAU_OAUTH_CLIENT_SECRET"),
							redirectUri: envPlaceholder("TAU_OAUTH_REDIRECT_URI"),
							callbackPort: 4317,
							callbackPath: envPlaceholder("TAU_OAUTH_CALLBACK_PATH"),
						},
					},
				},
			}),
		);

		const [server] = await loadStandaloneMcpConfig(tempDir);
		expect(server).toBeDefined();
		expect(server?.url).toBe("https://mcp.example.com/mcp");
		expect(server?.headers).toEqual({ Authorization: "Bearer test-token" });
		expect(server?.env).toEqual({ MCP_VALUE: "env-value" });
		expect(server?.auth).toEqual({
			type: "oauth",
			tokenUrl: "https://provider.example/token",
			clientId: "oauth-client-id",
			clientSecret: "oauth-client-secret",
		});
		expect(server?.oauth).toEqual({
			clientId: "oauth-client-id",
			clientSecret: "oauth-client-secret",
			redirectUri: "https://public.example/oauth/callback",
			callbackPort: 4317,
			callbackPath: "/oauth/callback",
		});
	});

	test("expands only the standalone oauth fields that are present", async () => {
		await fs.writeFile(
			path.join(tempDir, ".mcp.json"),
			JSON.stringify({
				mcpServers: {
					slack: {
						url: "https://slack.example.com/mcp",
						oauth: {
							redirectUri: envPlaceholder("TAU_OAUTH_REDIRECT_URI"),
							callbackPath: envPlaceholder("TAU_OAUTH_CALLBACK_PATH"),
						},
					},
				},
			}),
		);

		const [server] = await loadStandaloneMcpConfig(tempDir);
		expect(server).toBeDefined();
		expect(server?.oauth).toEqual({
			redirectUri: "https://public.example/oauth/callback",
			callbackPath: "/oauth/callback",
		});
		expect(server?.auth).toBeUndefined();
	});
});
