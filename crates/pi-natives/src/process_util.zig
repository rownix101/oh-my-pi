//! Shared process-signal helpers for the pi_natives addon.
//!
//! Consumed by the ps module (process-tree termination) and the pty module
//! (process-group termination waves). Kept deliberately tiny: the two POSIX
//! signal sentinels plus one process-group kill helper carrying the same
//! defensive guard as the Rust `pi_shell::process::kill_process_group` it
//! replaces.
//!
//! API (stable — the pty port codes against exactly this):
//!   pub const TERM_SIGNAL: i32   // POSIX SIGTERM / polite-termination sentinel
//!   pub const KILL_SIGNAL: i32   // POSIX SIGKILL / hard-termination sentinel
//!   pub fn killProcessGroup(pgid: i32, signal: i32) bool
//!
//! `signal` values are raw integers (the same space as the Rust i32
//! constants); platforms without POSIX signals (Windows) accept the call but
//! return false.

const std = @import("std");
const builtin = @import("builtin");

const os = builtin.os.tag;

/// POSIX `SIGTERM` / Windows polite-termination sentinel.
pub const TERM_SIGNAL: i32 = 15;

/// POSIX `SIGKILL` / Windows hard-termination sentinel.
pub const KILL_SIGNAL: i32 = 9;

/// Raw libc bindings for the non-Linux Unix path (std.posix.kill's typed SIG
/// enum differs per platform). Declared unconditionally but only referenced
/// from comptime-gated arms, so no symbols are emitted on Linux/Windows.
const libc = struct {
    extern fn kill(pid: c_int, sig: c_int) c_int;
    extern fn getpgid(pid: c_int) c_int;
};

/// Send `signal` to the process group `pgid` (`kill(-pgid, signal)`).
///
/// Returns false when process groups are unsupported on the platform
/// (Windows), when `pgid` is invalid, or — defense in depth — when `pgid` is
/// the calling process's own group: terminating the harness along with the
/// targets is never intended, mirroring `pi_shell::process::
/// kill_process_group`.
pub fn killProcessGroup(pgid: i32, signal: i32) bool {
    if (pgid <= 0) return false;
    switch (os) {
        .linux => {
            if (linuxSelfPgid() == pgid) return false;
            std.posix.kill(-pgid, @enumFromInt(signal)) catch return false;
            return true;
        },
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly, .haiku, .illumos => {
            const self_pgid = libc.getpgid(0);
            if (self_pgid > 0 and self_pgid == pgid) return false;
            return libc.kill(-pgid, signal) == 0;
        },
        else => return false, // Windows and anything else: no process groups
    }
}

/// The calling process's pgid, or 0 when unknown. `getpgid` cannot fail for
/// the calling process in practice; a non-positive result fails open so the
/// actual signal call decides (mirrors the Rust `is_self_process_group`).
fn linuxSelfPgid() i32 {
    const rc = std.os.linux.getpgid(0);
    if (rc > std.math.maxInt(i32)) return 0;
    return @intCast(rc);
}
