//! pi_natives — Node-API addon written in Zig (replacing the Rust/napi-rs
//! implementation). Module entry point: registers every export on the
//! exports object. The JS loader (`packages/natives/native/index.js` +
//! `loader-state.js`) is unchanged — this is a plain N-API addon like the
//! Rust one, including the version sentinel export it probes.

const napi = @import("napi.zig");
const tokens = @import("tokens.zig");
const vectors = @import("vectors.zig");

/// Version sentinel — exists solely so the JS loader can prove at load time
/// that the `.node` file on disk is from the same package release as the
/// `index.js` ESM wrapper invoking it. The name is bumped on every release to
/// match `packages/natives/package.json#version` (see `scripts/release.ts`).
fn versionSentinel(env: napi.napi_env, _: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var out: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &out);
    return out;
}

fn init(env: napi.napi_env, exports: napi.napi_value) callconv(.c) napi.napi_value {
    tokens.initModule();
    napi.registerFn(env, exports, "cosineSimilarityPairs", vectors.cosineSimilarityPairs);
    napi.registerFn(env, exports, "mmrRerankIndices", vectors.mmrRerankIndices);
    napi.registerFn(env, exports, "vectorIndexTopK", vectors.vectorIndexTopK);
    napi.registerFn(env, exports, "countTokens", tokens.countTokens);
    napi.registerFn(env, exports, "__ompSetZtokCounterPath", tokens.setCounterPath);
    napi.registerFn(env, exports, "__piNativesV17_2_9", versionSentinel);
    return exports;
}

// Node.js / Bun look up the `napi_register_module_v1` symbol in the shared
// library and call it with (env, exports).
export fn napi_register_module_v1(env: napi.napi_env, exports: napi.napi_value) napi.napi_value {
    return init(env, exports);
}
