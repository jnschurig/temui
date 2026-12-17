//! A filesystem error in words, for messages: "cannot read <path>:
//! permission denied". `FileNotFound` reads best in the caller's own
//! sentence ("there is no such file", "no such directory"), so callers say
//! that one themselves; the table words it only as a fallback.

const std = @import("std");

/// `err` in words, or its name when the table has none.
pub fn of(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "does not exist",
        error.NotDir => "not a directory",
        error.IsDir => "is a directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.NoSpaceLeft => "no space left on the device",
        error.ReadOnlyFileSystem => "the file system is read-only",
        error.NetworkNotFound => "network path not found",
        error.Timeout => "timed out",
        error.SymLinkLoop => "too many levels of symbolic links",
        error.NameTooLong => "name too long",
        error.BadPathName => "invalid path",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "too many open files",
        error.SystemResources, error.OutOfMemory => "out of memory",
        else => @errorName(err),
    };
}

test "of" {
    try std.testing.expectEqualStrings("permission denied", of(error.AccessDenied));
    try std.testing.expectEqualStrings("not a directory", of(error.NotDir));
    try std.testing.expectEqualStrings("InputOutput", of(error.InputOutput));
}
