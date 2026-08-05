/**
 * ArkType compatibility facade — `@oh-my-tau/omptype/ark`.
 *
 * Lets code written against arktype keep its imports and names while running
 * on the omptype lazy-JIT runtime: swap `from "arktype"` for
 * `from "@oh-my-tau/omptype/ark"` and nothing else changes. New code should
 * import `@oh-my-tau/omptype` directly.
 *
 * Compatibility affordance: `ArkError` / `ArkErrors` alias `TauError` /
 * `TauErrors`. All schema builders, including recursive `scope()`, are
 * re-exported unchanged.
 */
import { TauError, TauErrors } from "./errors";

export * from "./index";

export const ArkError = TauError;
export type ArkError = TauError;
export const ArkErrors = TauErrors;
export type ArkErrors = TauErrors;
