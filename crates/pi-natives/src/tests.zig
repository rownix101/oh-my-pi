//! Test root for `zig build test` — imports every algorithm module so all
//! their `test` blocks (including the vendored uucode/tiktoken-zig suites)
//! run in one binary.

comptime {
    _ = @import("vectors.zig");
    _ = @import("tokens.zig");
    _ = @import("diff.zig");
    _ = @import("keys.zig");
    _ = @import("prof.zig");
    _ = @import("file_lock.zig");
    _ = @import("task.zig");
    _ = @import("ps.zig");
    _ = @import("text.zig");
    _ = @import("walker.zig");
    _ = @import("globmatcher.zig");
    _ = @import("glob.zig");
    _ = @import("iofs.zig");
    _ = @import("workspace.zig");
    _ = @import("fd.zig");
    _ = @import("iso.zig");
    _ = @import("pty.zig");
    _ = @import("snapcompact.zig");
    _ = @import("snapcompact_napi.zig");
}
