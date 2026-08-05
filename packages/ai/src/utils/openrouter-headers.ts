import packageJson from "../../package.json" with { type: "json" };

export function getOpenRouterHeaders(): Record<string, string> {
	return {
		"User-Agent": `Oh-My-Tau/${packageJson.version}`,
		"HTTP-Referer": "https://omp.sh/",
		"X-OpenRouter-Title": "Oh-My-Tau",
		"X-OpenRouter-Categories": "cli-agent",
		"X-OpenRouter-Cache": "true",
		"X-OpenRouter-Cache-TTL": "3600",
	};
}
