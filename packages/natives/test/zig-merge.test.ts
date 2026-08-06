/**
 * Contract tests for the Rust→Zig hybrid addon loading (`mergeZigAddon`).
 *
 * During the migration the loader overlays the Zig addon
 * (`pi_natives.zig.<tag>.node`, built by `scripts/build-zig-natives.ts`) over
 * the Rust addon: exports ported to Zig win, everything else still comes from
 * Rust. The contract pinned here:
 *   - an existing Zig candidate is loaded and its exports overlay the bindings;
 *   - a missing candidate is a no-op (Rust stands alone);
 *   - a Zig addon failing sentinel validation (stale release file) is skipped,
 *     never fatal;
 *   - in workspace dev (validation skipped) the overlay still happens.
 */
import { describe, expect, it } from "bun:test";
import * as fs from "node:fs/promises";
import * as os from "node:os";
import * as path from "node:path";
import { mergeZigAddon } from "../native/loader-state.js";

function ctxFor(zigCandidates: string[], isWorkspaceLoad = true) {
	return {
		zigCandidates,
		isWorkspaceLoad,
		versionSentinelExport: "__piNativesV17_2_9",
	};
}

async function withCandidateDir(files: Record<string, string>, test: (dir: string) => void) {
	const dir = await fs.mkdtemp(path.join(os.tmpdir(), "pi-natives-zig-merge-"));
	try {
		for (const [name, contents] of Object.entries(files)) {
			await fs.writeFile(path.join(dir, name), contents);
		}
		test(dir);
	} finally {
		await fs.rm(dir, { recursive: true, force: true });
	}
}

describe("mergeZigAddon: hybrid Rust/Zig addon loading", () => {
	it("overlays exports of an existing Zig candidate over the Rust bindings", () => {
		withCandidateDir({ "pi_natives.zig.linux-x64.node": "zig" }, dir => {
			const candidate = path.join(dir, "pi_natives.zig.linux-x64.node");
			const require_ = (id: string) => (id === candidate ? { countTokens: () => 2, grep: () => "zig-grep" } : {});
			const bindings = { grep: () => "rust-grep", visibleWidth: () => 5 };
			mergeZigAddon(ctxFor([candidate]), bindings, require_);
			expect(bindings.countTokens()).toBe(2);
			expect(bindings.grep()).toBe("zig-grep"); // ported export wins
			expect(bindings.visibleWidth()).toBe(5); // unported export stays Rust
		});
	});

	it("is a no-op when no Zig candidate exists", () => {
		withCandidateDir({}, dir => {
			const bindings = { grep: () => "rust-grep" };
			expect(() => mergeZigAddon(ctxFor([path.join(dir, "missing.node")]), bindings, () => ({}))).not.toThrow();
			expect(bindings.grep()).toBe("rust-grep");
		});
	});

	it("skips a Zig addon that fails sentinel validation in a release install", () => {
		withCandidateDir({ "pi_natives.zig.linux-x64.node": "stale" }, dir => {
			const candidate = path.join(dir, "pi_natives.zig.linux-x64.node");
			const require_ = () => ({ __piNativesV16_3_10: () => {}, countTokens: () => 999 });
			const bindings = { countTokens: () => 2 }; // Rust version
			// Non-workspace ctx: the stale sentinel must reject, and the merge must
			// stay non-fatal, leaving the Rust binding intact.
			mergeZigAddon(ctxFor([candidate], false), bindings, require_);
			expect(bindings.countTokens()).toBe(2);
		});
	});

	it("overlays even when the loaded candidate is a stale file in workspace dev", () => {
		withCandidateDir({ "pi_natives.zig.linux-x64.node": "dev-stale" }, dir => {
			const candidate = path.join(dir, "pi_natives.zig.linux-x64.node");
			const require_ = () => ({ countTokens: () => 7 });
			const bindings = { countTokens: () => 2 };
			mergeZigAddon(ctxFor([candidate], true), bindings, require_);
			expect(bindings.countTokens()).toBe(7); // workspace dev trusts local builds
		});
	});
});
