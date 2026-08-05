import ultracodeNotice from "../prompts/system/ultracode-notice.md" with { type: "text" };
import { createGradientHighlighter, type KeywordHighlighter } from "./gradient-highlight";
import { magicKeywordRegex } from "./magic-keyword-boundary";
import { keywordInProse } from "./markdown-prose";

/**
 * "ultracode" keyword support, mirroring Claude Code's affordance.
 *
 * Typing the standalone word in the input editor paints it with a hot
 * magenta→red gradient ({@link highlightUltracode}); submitting a message that
 * mentions it appends a hidden {@link ULTRACODE_NOTICE} steering the model to
 * author a dynamic workflow script through the `workflow` tool, and the
 * session's auto-thinking resolves the turn to `xhigh` when the model exposes
 * that tier (see `applyAutoThinkingLevel`). Matching is prose-delimited and
 * case-sensitive (lowercase only), so "ultracoding", "Ultracode", or
 * "ultracode.ts" never trigger either behavior.
 */

// Detection: lowercase keyword flanked by prose punctuation, whitespace, or a string edge.
const ULTRACODE_WORD = magicKeywordRegex("ultracode");

/** Hidden system notice appended after a user message that mentions "ultracode". */
export const ULTRACODE_NOTICE: string = ultracodeNotice.trim();

/**
 * Whether `text` contains the standalone keyword "ultracode" (lowercase,
 * prose-delimited) in prose — never inside a code block, inline code span,
 * or XML/HTML section.
 */
export function containsUltracode(text: string): boolean {
	return keywordInProse(text, ULTRACODE_WORD);
}

/**
 * Highlight every standalone "ultracode" in `text` for editor display with a
 * hot magenta→red gradient (hue 300..360), visually distinct from ultrathink's
 * full-spectrum rainbow, orchestrate's teal→violet, and workflowz's amber→green.
 */
export const highlightUltracode: KeywordHighlighter = createGradientHighlighter({
	probe: /ultracode/,
	highlight: magicKeywordRegex("ultracode", "g"),
	stops: 14,
	hue: t => 300 + t * 60,
});
