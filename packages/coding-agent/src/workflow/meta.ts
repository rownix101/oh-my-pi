/**
 * Parsing of workflow script `meta` blocks.
 *
 * A workflow script begins with a literal `export const meta = { … }`
 * declaration (Claude Code contract). The runner extracts that object to learn
 * name/description/phases BEFORE executing the body, and runs the remainder of
 * the file (the body) in the eval JS runtime. `meta` must be a plain data
 * literal — strings, numbers, booleans, arrays, nested objects — no functions
 * or references.
 */
import type { WorkflowMeta } from "./types";

const META_DECL_RE = /^\s*(?:export\s+)?const\s+meta\s*=\s*/;

export interface WorkflowSourceSplit {
	/** Parsed meta, or `null` when the script declares none (defaults apply). */
	meta: WorkflowMeta | null;
	/** Script source with the meta declaration blanked out (safe to run as a cell). */
	body: string;
}

/** Locate the meta declaration. Returns the range of the whole statement. */
function findMetaDeclaration(source: string): { valueStart: number; valueEnd: number } | null {
	const match = META_DECL_RE.exec(source);
	if (!match) return null;
	const valueStart = match.index + match[0].length;

	// Skip whitespace, then expect `{` (or a parenthesized literal).
	let i = valueStart;
	while (i < source.length && /\s/.test(source[i])) i++;
	if (i >= source.length) return null;
	if (source[i] === "(") {
		// Tolerate `meta = ({ ... })`.
		const inner = findBalancedLiteral(source, i);
		if (!inner) return null;
		return { valueStart: inner.start, valueEnd: inner.end };
	}
	if (source[i] !== "{") return null;
	const literal = findBalancedLiteral(source, i);
	if (!literal) return null;
	return { valueStart: literal.start, valueEnd: literal.end };
}

/**
 * Scan a balanced `{…}` / `(…)` literal starting at `openIndex` (which must be
 * `{` or `(`), honoring string literals and line/block comments. Returns the
 * inclusive start/end of the literal.
 */
function findBalancedLiteral(source: string, openIndex: number): { start: number; end: number } | null {
	const open = source[openIndex];
	const close = open === "{" ? "}" : ")";
	let depth = 0;
	let i = openIndex;
	while (i < source.length) {
		const ch = source[i];
		if (ch === '"' || ch === "'" || ch === "`") {
			i = skipString(source, i);
			continue;
		}
		if (ch === "/" && source[i + 1] === "/") {
			const nl = source.indexOf("\n", i);
			if (nl === -1) return null;
			i = nl + 1;
			continue;
		}
		if (ch === "/" && source[i + 1] === "*") {
			const end = source.indexOf("*/", i + 2);
			if (end === -1) return null;
			i = end + 2;
			continue;
		}
		if (ch === open) depth++;
		else if (ch === close) {
			depth--;
			if (depth === 0) return { start: openIndex, end: i + 1 };
		}
		i++;
	}
	return null;
}

/** Advance past a string literal starting at `start` (the opening quote). */
function skipString(source: string, start: number): number {
	const quote = source[start];
	let i = start + 1;
	while (i < source.length) {
		const ch = source[i];
		if (ch === "\\") {
			i += 2;
			continue;
		}
		if (ch === quote) return i + 1;
		// Template literals may nest `${…}` — jump past the expression.
		if (quote === "`" && ch === "$" && source[i + 1] === "{") {
			const expr = findBalancedLiteral(source, i + 1);
			if (expr) {
				i = expr.end;
				continue;
			}
		}
		if (quote === "`" && ch === "\n") return i + 1;
		i++;
	}
	return source.length;
}

/**
 * Split a workflow script into its `meta` block and runnable body. The body
 * blanks the meta statement out (keeping line numbers stable) so it runs as an
 * eval cell without leaking the `export`.
 */
export function splitWorkflowSource(source: string): WorkflowSourceSplit {
	const decl = findMetaDeclaration(source);
	if (!decl) {
		return { meta: null, body: source };
	}
	const literal = source.slice(decl.valueStart, decl.valueEnd);
	let meta: WorkflowMeta | null = null;
	try {
		// The literal is a plain data object written by the model. `new Function`
		// evaluates it in isolation; nothing else from the script can run here.
		const evaluated = new Function(`return (${literal});`)() as unknown;
		if (evaluated && typeof evaluated === "object" && typeof (evaluated as { name?: unknown }).name === "string") {
			meta = {
				name: (evaluated as { name: string }).name,
				...(typeof (evaluated as { description?: unknown }).description === "string"
					? { description: (evaluated as { description: string }).description }
					: {}),
				...(Array.isArray((evaluated as { phases?: unknown }).phases) &&
				(evaluated as { phases: unknown[] }).phases.every(p => typeof p === "string")
					? { phases: (evaluated as { phases: string[] }).phases }
					: {}),
			};
		}
	} catch {
		meta = null;
	}
	// Blank the declaration (from its start through the literal) to keep the
	// body's line numbers aligned with the original file.
	const stmtStart = META_DECL_RE.exec(source)!.index;
	const body = source.slice(0, stmtStart) + " ".repeat(decl.valueEnd - stmtStart) + source.slice(decl.valueEnd);
	return { meta, body };
}

/** Default meta when the script declares none: derived from the file name. */
export function metaFromFilename(name: string, source: string): WorkflowMeta {
	const split = splitWorkflowSource(source);
	if (split.meta) return split.meta;
	return { name };
}

/**
 * Validate a workflow name for use as a command (slash commands are
 * lowercase kebab identifiers). Returns an error message or null.
 */
export function validateWorkflowName(name: string): string | null {
	if (!/^[a-z0-9][a-z0-9-]*$/.test(name)) {
		return "workflow name must be lowercase letters, digits, and hyphens (e.g. audit-routes)";
	}
	if (name.length > 64) return "workflow name must be at most 64 characters";
	return null;
}
