import { beforeAll, describe, expect, it } from "bun:test";
import { initTheme } from "@oh-my-tau/tau/modes/theme/theme";
import { containsUltracode, highlightUltracode, ULTRACODE_NOTICE } from "@oh-my-tau/tau/modes/ultracode";

beforeAll(() => {
	// highlightUltracode reads the global theme's color mode.
	initTheme();
});

describe("ultracode keyword detection", () => {
	it("matches the lowercase trigger word delimited by whitespace or a string edge", () => {
		expect(containsUltracode("ultracode")).toBe(true);
		expect(containsUltracode("ultracode: audit every route handler")).toBe(true);
		expect(containsUltracode("please ultracode this migration")).toBe(true);
		expect(containsUltracode("run an ultracode pass over the repo")).toBe(true);
	});

	it("matches the lowercase trigger word beside prose punctuation and quotes", () => {
		for (const text of ["do it. ultracode.", "please ultracode, then report", 'say "ultracode" now']) {
			expect(containsUltracode(text)).toBe(true);
		}
	});

	it("ignores casing, inflections, and path-embedded forms", () => {
		expect(containsUltracode("Ultracode")).toBe(false);
		expect(containsUltracode("ULTRACODE")).toBe(false);
		expect(containsUltracode("ultracoding the build")).toBe(false);
		expect(containsUltracode("ultracodex")).toBe(false);
		// A path/extension must not trigger even though sentence punctuation does.
		expect(containsUltracode("src/modes/ultracode.ts")).toBe(false);
		expect(containsUltracode("nothing to see here")).toBe(false);
	});
});

describe("ultracode keyword highlighting", () => {
	it("decorates the keyword with zero-width escapes, preserving visible text", () => {
		const input = "please ultracode this";
		const decorated = highlightUltracode(input);
		expect(decorated).not.toBe(input);
		expect(decorated).toContain("\x1b");
		expect(Bun.stripANSI(decorated)).toBe(input);
	});

	it("decorates punctuation-adjacent prose while preserving visible text", () => {
		const input = 'please "ultracode," then continue';
		const decorated = highlightUltracode(input);
		expect(decorated).not.toBe(input);
		expect(Bun.stripANSI(decorated)).toBe(input);
	});

	it("leaves text without the standalone keyword untouched", () => {
		// Probe hits the substring but token/path boundaries fail — no decoration.
		expect(highlightUltracode("ultracoding builds")).toBe("ultracoding builds");
		expect(highlightUltracode("Ultracode this")).toBe("Ultracode this");
		const filePath = "src/modes/ultracode.ts";
		expect(highlightUltracode(filePath)).toBe(filePath);
	});
});

describe("ultracode notice", () => {
	it("steers the model toward the workflow tool with the script contract", () => {
		expect(ULTRACODE_NOTICE).toContain("**ultracode** keyword");
		expect(ULTRACODE_NOTICE).toContain("`workflow` tool");
		expect(ULTRACODE_NOTICE).toContain("`export const meta = {");
		expect(ULTRACODE_NOTICE).toContain("`resumeFromRunId`");
	});
});
