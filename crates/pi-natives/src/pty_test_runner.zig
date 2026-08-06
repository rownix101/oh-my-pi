//! Test runner for `pty.zig`.
//!
//! The pty tests exercise `runPtySync` and the POSIX layer with in-process
//! sinks — no JS host — but `Args.deinit` releases the (never-created, null)
//! tsfns, which is the one N-API symbol the test binary must resolve at link
//! time. This stub satisfies it; it is never called by the tests.
//!
//! Run with:
//!   zig test src/pty_test_runner.zig -lc \
//!     --cache-dir /tmp/zig-cache-ptyport-tests --name pty_tests

const napi = @import("napi.zig");
const pty = @import("pty.zig");

export fn napi_release_threadsafe_function(
    _: napi.napi_threadsafe_function,
    _: napi.napi_threadsafe_function_release_mode,
) napi.napi_status {
    return .ok;
}

test {
    _ = pty;
}
