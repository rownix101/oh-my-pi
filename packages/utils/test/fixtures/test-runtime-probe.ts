import { isBunTestRuntime } from "@oh-my-tau/pi-utils/env";

process.stdout.write(JSON.stringify(isBunTestRuntime()));
