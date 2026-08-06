//! pi_natives — Node-API addon written in Zig (replacing the Rust/napi-rs
//! implementation). Module entry point: registers every export on the
//! exports object. The JS loader (`packages/natives/native/index.js` +
//! `loader-state.js`) is unchanged — this is a plain N-API addon like the
//! Rust one, including the version sentinel export it probes.

const napi = @import("napi.zig");
const tokens = @import("tokens.zig");
const vectors = @import("vectors.zig");
const diff = @import("diff.zig");
const keys = @import("keys.zig");
const prof = @import("prof.zig");
const file_lock = @import("file_lock.zig");
const text = @import("text.zig");
const ps = @import("ps.zig");
const pty = @import("pty.zig");
const snapcompact_napi = @import("snapcompact_napi.zig");
const iso = @import("iso.zig");
const fd = @import("fd.zig");
const glob = @import("glob.zig");
const iofs = @import("iofs.zig");
const workspace = @import("workspace.zig");

/// Version sentinel — exists solely so the JS loader can prove at load time
/// that the `.node` file on disk is from the same package release as the
/// `index.js` ESM wrapper invoking it. The name is bumped on every release to
/// match `packages/natives/package.json#version` (see `scripts/release.ts`).
fn versionSentinel(env: napi.napi_env, _: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var out: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &out);
    return out;
}

/// Best-effort no-op called by the JS loader right after dlopen
/// (`installNativeTokioRuntime` in packages/natives/native/loader-state.js).
/// The Rust addon installs a bounded Tokio runtime here so napi-rs async
/// tasks don't fight over thread-pool creation at first use; Zig needs no
/// runtime, so this exists purely to keep the loader callable.
fn ompInstallTokioRuntime(env: napi.napi_env, _: napi.napi_callback_info) callconv(.c) napi.napi_value {
    var out: napi.napi_value = undefined;
    _ = napi.napi_get_undefined(env, &out);
    return out;
}

fn init(env: napi.napi_env, exports: napi.napi_value) callconv(.c) napi.napi_value {
    napi.registerFn(env, exports, "cosineSimilarityPairs", vectors.cosineSimilarityPairs);
    napi.registerFn(env, exports, "mmrRerankIndices", vectors.mmrRerankIndices);
    napi.registerFn(env, exports, "vectorIndexTopK", vectors.vectorIndexTopK);
    napi.registerFn(env, exports, "countTokens", tokens.countTokens);
    napi.registerFn(env, exports, "diffLines", diff.diffLines);
    napi.registerFn(env, exports, "diffLineRuns", diff.diffLineRuns);
    napi.registerFn(env, exports, "structuredPatchHunks", diff.structuredPatchHunks);
    napi.registerFn(env, exports, "diffWords", diff.diffWords);
    napi.registerFn(env, exports, "parseKey", keys.parseKey);
    napi.registerFn(env, exports, "parseKittySequence", keys.parseKittySequence);
    napi.registerFn(env, exports, "matchesKittySequence", keys.matchesKittySequence);
    napi.registerFn(env, exports, "matchesLegacySequence", keys.matchesLegacySequence);
    napi.registerFn(env, exports, "matchesKey", keys.matchesKey);
    keys.registerKeyEventType(env, exports);
    napi.registerFn(env, exports, "getWorkProfile", prof.getWorkProfile);
    file_lock.register(env, exports); // FileLock class (static tryAcquire + constructor)
    ps.register(env, exports); // Process class (static fromPid/fromPath) + ProcessStatus enum
    pty.register(env, exports); // PtySession class
    napi.registerFn(env, exports, "visibleWidth", text.visibleWidth);
    napi.registerFn(env, exports, "sliceWithWidth", text.sliceWithWidth);
    napi.registerFn(env, exports, "truncateToWidth", text.truncateToWidth);
    napi.registerFn(env, exports, "wrapTextWithAnsi", text.wrapTextWithAnsi);
    napi.registerFn(env, exports, "extractSegments", text.extractSegments);
    napi.registerFn(env, exports, "setHangulCompatJamoWidthOverride", text.setHangulCompatJamoWidthOverride);
    if (text.createEllipsisObject(env) catch null) |ellipsis| {
        _ = napi.napi_set_named_property(env, exports, "Ellipsis", ellipsis);
    }
    napi.registerFn(env, exports, "renderSnapcompactPng", snapcompact_napi.renderSnapcompactPng);
    napi.registerFn(env, exports, "snapcompactSupportedChars", snapcompact_napi.snapcompactSupportedChars);
    napi.registerFn(env, exports, "isoBackend", iso.isoBackend);
    napi.registerFn(env, exports, "isoProbe", iso.isoProbe);
    napi.registerFn(env, exports, "isoResolve", iso.isoResolve);
    napi.registerFn(env, exports, "isoStart", iso.isoStart);
    napi.registerFn(env, exports, "isoStop", iso.isoStop);
    napi.registerFn(env, exports, "isoDiff", iso.isoDiff);
    napi.registerFn(env, exports, "isoIsUnavailableError", iso.isoIsUnavailableError);
    iso.registerIsoEnums(env, exports);
    napi.registerFn(env, exports, "fuzzyFind", fd.fuzzyFind);
    napi.registerFn(env, exports, "glob", glob.glob);
    napi.registerFn(env, exports, "invalidateFsScanCache", iofs.invalidateFsScanCache);
    iofs.registerFileType(env, exports); // FileType enum object (File=1, Dir=2, Symlink=3)
    napi.registerFn(env, exports, "listWorkspace", workspace.listWorkspace);
    napi.registerFn(env, exports, "__ompInstallTokioRuntime", ompInstallTokioRuntime);
    napi.registerFn(env, exports, "__piNativesV17_2_9", versionSentinel);
    return exports;
}

// Node.js / Bun look up the `napi_register_module_v1` symbol in the shared
// library and call it with (env, exports).
export fn napi_register_module_v1(env: napi.napi_env, exports: napi.napi_value) napi.napi_value {
    return init(env, exports);
}
