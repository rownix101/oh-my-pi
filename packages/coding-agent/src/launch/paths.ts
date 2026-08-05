import * as path from "node:path";
import { getDaemonRuntimeDir } from "@oh-my-tau/pi-utils";

/** Resolve the private runtime directory shared by tau processes in one project directory. */
export { getDaemonRuntimeDir as daemonRuntimeDir };

/** Resolve the Unix socket or Windows named pipe used by one daemon broker scope. */
export function daemonBrokerEndpoint(projectDir: string, runtimeDir: string): string {
	if (process.platform === "win32") {
		const key = Bun.hash.wyhash(path.resolve(projectDir)).toString(16).padStart(16, "0");
		return `\\\\.\\pipe\\tau-daemon-${key}`;
	}
	return path.join(runtimeDir, "broker.sock");
}
