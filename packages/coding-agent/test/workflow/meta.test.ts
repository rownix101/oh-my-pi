import { describe, expect, it } from "bun:test";
import { splitWorkflowSource, validateWorkflowName } from "../../src/workflow/meta";

describe("splitWorkflowSource", () => {
	it("parses name, description, and phases from the meta block", () => {
		const source = `export const meta = {
  name: "audit-routes",
  description: "Audit every route handler for missing auth checks",
  phases: ["discover", "audit", "verify"],
}

const found = await agent("list files")
return found
`;
		const { meta, body } = splitWorkflowSource(source);
		expect(meta).toEqual({
			name: "audit-routes",
			description: "Audit every route handler for missing auth checks",
			phases: ["discover", "audit", "verify"],
		});
		// The body keeps the script's body and its line numbers, with the meta
		// declaration blanked out so it runs as a cell.
		expect(body).toContain('const found = await agent("list files")');
		expect(body).not.toContain("export const meta");
	});

	it("survives braces inside strings and comments in the meta literal", () => {
		const source = `export const meta = {
  name: "braces",
  // note the { } inside this comment
  description: "uses {curly} braces in a string",
}

return 1
`;
		const { meta } = splitWorkflowSource(source);
		expect(meta).toEqual({ name: "braces", description: "uses {curly} braces in a string" });
	});

	it("tolerates template literals with nested expressions", () => {
		const source = `export const meta = {
  name: "tmpl",
  description: \`costs $\{2 + 3} braces\`,
}

return 1
`;
		const { meta } = splitWorkflowSource(source);
		expect(meta?.description).toBe("costs 5 braces");
	});

	it("returns null meta and the full source when no meta is declared", () => {
		const source = `const x = 1
return x
`;
		const { meta, body } = splitWorkflowSource(source);
		expect(meta).toBeNull();
		expect(body).toBe(source);
	});

	it("returns null meta for a malformed literal instead of throwing", () => {
		const source = `export const meta = { name: "broken"
`;
		const { meta, body } = splitWorkflowSource(source);
		expect(meta).toBeNull();
		expect(body).toBe(source);
	});

	it("rejects non-object metas (e.g. a string literal)", () => {
		const source = `export const meta = "just-a-name"
return 1
`;
		const { meta } = splitWorkflowSource(source);
		expect(meta).toBeNull();
	});
});

describe("validateWorkflowName", () => {
	it("accepts kebab-case names", () => {
		expect(validateWorkflowName("audit-routes")).toBeNull();
		expect(validateWorkflowName("deep-research-2")).toBeNull();
	});
	it("rejects uppercase, spaces, and non-ASCII", () => {
		expect(validateWorkflowName("Audit")).not.toBeNull();
		expect(validateWorkflowName("audit routes")).not.toBeNull();
		expect(validateWorkflowName("审计")).not.toBeNull();
	});
});
