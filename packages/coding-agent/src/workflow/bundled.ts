/**
 * Bundled workflows: built-in scripts shipped with the CLI, resolvable by
 * `name` through the `workflow` tool and as `/name` commands.
 */
import type { WorkflowMeta } from "./types";

export interface BundledWorkflow {
	name: string;
	meta: WorkflowMeta;
	source: string;
}

const researchSource = `export const meta = {
  name: "research",
  description: "Research a question across several angles and synthesize a cited report",
  phases: ["research", "synthesize"],
}

const question = typeof args === "string" && args.trim() ? args : args && typeof args === "object" && typeof args.question === "string" ? args.question : ""

if (!question) throw new Error("research workflow requires a question (string or { question })")

const angles = await agent(\`Break down this research question into 3-5 distinct angles to investigate, and return them as an array of strings: \${question}\`, {
  schema: { type: "object", required: ["angles"], properties: { angles: { type: "array", items: { type: "string" } } } },
})

phase("research")
const findings = await pipeline(angles.angles, angle =>
  agent(\`Research this angle and return the key findings with supporting source URLs. Angle: \${angle}. Question: \${question}\`, {
    label: angle.slice(0, 40),
    schema: { type: "object", required: ["findings"], properties: { findings: { type: "array", items: { type: "object", required: ["claim", "sources"], properties: { claim: { type: "string" }, sources: { type: "array", items: { type: "string" } } } } } } },
  }),
)

phase("synthesize")
const report = await agent(\`Synthesize the following per-angle findings into one coherent, cited answer to the question. Cross-check the claims: drop claims that are contradicted by other findings, and mark claims you cannot verify as unverified. Question: \${question}\\n\\nFindings: \${JSON.stringify(findings.filter(Boolean))}\`, {
  label: "synthesize",
})

return report
`;

const BUNDLED_WORKFLOWS: BundledWorkflow[] = [
	{
		name: "research",
		meta: {
			name: "research",
			description: "Research a question across several angles and synthesize a cited report",
			phases: ["research", "synthesize"],
		},
		source: researchSource,
	},
];

/** Resolve a bundled workflow by name. */
export function resolveBundledWorkflow(name: string): BundledWorkflow | undefined {
	return BUNDLED_WORKFLOWS.find(workflow => workflow.name === name);
}

export function listBundledWorkflows(): BundledWorkflow[] {
	return BUNDLED_WORKFLOWS;
}
