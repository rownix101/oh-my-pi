#!/usr/bin/env bun
/**
 * Zig driver for the pi_natives addon — the dev/host build entry for the
 * Rust→Zig migration.
 *
 * Usage: bun scripts/build-zig-natives.ts [target...] [--dest <dir>]
 *
 * Targets:
 *   host         - this machine (default). Installs pi_natives.zig.<platform>-<arch>.node
 *   linux-x64, linux-arm64, linux-musl-x64, linux-musl-arm64, win32-x64,
 *   darwin-x64, darwin-arm64 — explicit cross targets (zig cross-compiles
 *   linux/win32 from any host; darwin requires a macOS host for the SDK).
 *
 * Output: <dest>/pi_natives.zig.<tag>.node — a *supplementary* addon. The
 * loader (packages/natives/native/loader-state.js) overlays it over the Rust
 * addon when both are present: exports ported to Zig win, everything else
 * still comes from the Rust `pi_natives.<tag>.node`. During the migration the
 * Rust/Bazel pipeline (scripts/bazel-natives.ts) still ships the full-surface
 * addon; once the surface is fully ported this script's output becomes the
 * primary addon and the bazel pipeline is retired.
 *
 * musl targets use a distinct basename (pi_natives.zig.linux-musl-x64.node)
 * so gnu and musl builds never clobber each other, unlike the Rust pipeline's
 * shared-basename design.
 */
import * as fs from "node:fs/promises";
import * as path from "node:path";

const repoRoot = path.join(import.meta.dir, "..");
const nativesCrate = path.join(repoRoot, "crates", "pi-natives");

/** target tag → { zigTarget, installName }. host is resolved at runtime. */
const TARGETS: Record<string, { zigTarget?: string; installName: (platform: string, arch: string) => string; darwinOnly?: boolean }> = {
	host: { installName: (_platform, arch) => "" }, // resolved below
	"linux-x64": { zigTarget: "x86_64-linux-gnu", installName: () => "pi_natives.zig.linux-x64.node" },
	"linux-arm64": { zigTarget: "aarch64-linux-gnu", installName: () => "pi_natives.zig.linux-arm64.node" },
	"linux-musl-x64": { zigTarget: "x86_64-linux-musl", installName: () => "pi_natives.zig.linux-musl-x64.node" },
	"linux-musl-arm64": { zigTarget: "aarch64-linux-musl", installName: () => "pi_natives.zig.linux-musl-arm64.node" },
	"win32-x64": { zigTarget: "x86_64-windows-gnu", installName: () => "pi_natives.zig.win32-x64.node" },
	"darwin-arm64": { zigTarget: "aarch64-macos", installName: () => "pi_natives.zig.darwin-arm64.node", darwinOnly: true },
	"darwin-x64": { zigTarget: "x86_64-macos", installName: () => "pi_natives.zig.darwin-x64.node", darwinOnly: true },
};

function hostInstallName(platform: string, arch: string): string {
	return `pi_natives.zig.${platform}-${arch}.node`;
}

function resolveZigBinary(): string {
	const bin = Bun.which("zig");
	if (!bin) {
		throw new Error(
			"`zig` not found on PATH. Install zig 0.16.0 (https://ziglang.org/download/) — the pi_natives Zig addon builds with it.",
		);
	}
	return bin;
}

async function runZig(bin: string, args: string[], cwd: string): Promise<void> {
	const proc = Bun.spawn([bin, "build", ...args], { cwd, stdout: "inherit", stderr: "inherit" });
	const exitCode = await proc.exited;
	if (exitCode !== 0) {
		throw new Error(`zig build ${args.join(" ")} failed (exit ${exitCode})`);
	}
}

/** Copy the built addon into dest atomically (tmp + rename), like installAddon in bazel-natives.ts. */
async function installAddon(sourcePath: string, destPath: string): Promise<void> {
	const tempPath = `${destPath}.tmp.${process.pid}`;
	await fs.copyFile(sourcePath, tempPath);
	await fs.chmod(tempPath, 0o644);
	try {
		await fs.rename(tempPath, destPath);
	} catch (err) {
		await fs.unlink(tempPath).catch(() => {});
		throw err;
	}
}

async function main(): Promise<void> {
	const argv = process.argv.slice(2);
	const destIndex = argv.indexOf("--dest");
	let destDir = path.join(repoRoot, "packages/natives/native");
	let targets: string[] = [];
	if (destIndex !== -1) {
		const destValue = argv[destIndex + 1];
		if (!destValue) throw new Error("--dest requires a directory argument");
		destDir = path.resolve(destValue);
		targets = argv.slice(0, destIndex).concat(argv.slice(destIndex + 2));
	} else {
		targets = argv;
	}
	if (targets.some(arg => arg.startsWith("-"))) {
		throw new Error(`Unknown flag "${targets.find(arg => arg.startsWith("-"))}"`);
	}

	const zig = resolveZigBinary();
	const platform = process.platform === "win32" ? "win32" : process.platform === "darwin" ? "darwin" : "linux";
	const arch = process.arch === "arm64" ? "arm64" : process.arch === "x64" ? "x64" : process.arch;

	const resolvedTargets = targets.length > 0 ? targets : ["host"];
	const installs: Array<{ tag: string; zigTarget: string | null; installName: string }> = [];

	for (const tag of resolvedTargets) {
		const spec = TARGETS[tag];
		if (!spec) {
			throw new Error(`Unknown native target "${tag}". Known targets: ${Object.keys(TARGETS).join(", ")}`);
		}
		if (spec.darwinOnly && platform !== "darwin") {
			throw new Error(
				`Target "${tag}" requires a macOS host (zig cannot link the macOS SDK on ${platform}). Build it on a macOS runner.`,
			);
		}
		if (tag === "host") {
			installs.push({ tag, zigTarget: null, installName: hostInstallName(platform, arch) });
		} else {
			installs.push({ tag, zigTarget: spec.zigTarget ?? null, installName: spec.installName(platform, arch) });
		}
	}

	const tmpPrefix = `/tmp/zig-out-build-zig-natives-${process.pid}`;
	for (const install of installs) {
		const targetArgs = install.zigTarget ? ["-Dtarget=" + install.zigTarget] : [];
		console.log(`$ zig build ${targetArgs.join(" ")} --prefix ${tmpPrefix}`);
		await runZig(zig, [...targetArgs, "--prefix", tmpPrefix], nativesCrate);
		const built = path.join(tmpPrefix, "lib", "pi_natives.node");
		await fs.mkdir(destDir, { recursive: true });
		const destPath = path.join(destDir, install.installName);
		await installAddon(built, destPath);
		console.log(`installed ${install.installName} → ${destPath}`);
	}
	await fs.rm(tmpPrefix, { recursive: true, force: true }).catch(() => {});
}

if (import.meta.main) {
	try {
		await main();
	} catch (err) {
		console.error(err instanceof Error ? err.message : String(err));
		process.exit(1);
	}
}
