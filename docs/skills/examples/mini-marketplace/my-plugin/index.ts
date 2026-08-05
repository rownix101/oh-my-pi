// @ts-nocheck — example file; install @oh-my-tau/tau before running
import type { ExtensionAPI } from "@oh-my-tau/tau";

export default function myPlugin(pi: ExtensionAPI) {
  pi.on("session_start", async (_event, ctx) => {
    ctx.ui.notify("my-plugin loaded from example marketplace!", "info");
  });
}
