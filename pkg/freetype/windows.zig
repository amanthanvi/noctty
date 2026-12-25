const std = @import("std");
const windows = std.os.windows;
const c = @import("c.zig").c;
const Error = @import("errors.zig").Error;

const alloc = std.heap.c_allocator;

/// A file mapped read-only as a FreeType stream. This is what FreeType does
/// with a path itself, but it opens the file with CreateFileA.
pub const MappedFile = struct {
    /// Map the file at `path`, which is UTF-8. The stream's close function
    /// frees it.
    pub fn open(path: []const u8) Error!*c.FT_StreamRec {
        const path_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CannotOpenResource,
        };
        defer alloc.free(path_w);

        const file = CreateFileW(
            path_w.ptr,
            GENERIC_READ,
            FILE_SHARE_READ,
            null,
            OPEN_EXISTING,
            0,
            null,
        );
        if (file == windows.INVALID_HANDLE_VALUE) return error.CannotOpenResource;
        defer windows.CloseHandle(file);

        var size: i64 = undefined;
        if (GetFileSizeEx(file, &size) == 0) return error.CannotOpenStream;
        const stream_size = std.math.cast(c_ulong, size) orelse return error.CannotOpenStream;

        // The view keeps the mapping and the file open.
        const mapping = CreateFileMappingW(
            file,
            null,
            PAGE_READONLY,
            0,
            0,
            null,
        ) orelse return error.CannotOpenStream;
        defer windows.CloseHandle(mapping);
        const view = MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, 0) orelse
            return error.CannotOpenStream;
        errdefer _ = UnmapViewOfFile(view);

        const stream = try alloc.create(c.FT_StreamRec);
        stream.* = std.mem.zeroes(c.FT_StreamRec);
        stream.base = view;
        stream.size = stream_size;
        stream.close = &close;
        return stream;
    }

    fn close(stream: c.FT_Stream) callconv(.c) void {
        const ptr: *c.FT_StreamRec = stream;
        _ = UnmapViewOfFile(ptr.base);
        alloc.destroy(ptr);
    }
};

const GENERIC_READ: windows.DWORD = 0x80000000;
const FILE_SHARE_READ: windows.DWORD = 0x00000001;
const OPEN_EXISTING: windows.DWORD = 3;
const PAGE_READONLY: windows.DWORD = 0x02;
const FILE_MAP_READ: windows.DWORD = 0x0004;

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: windows.DWORD,
    dwShareMode: windows.DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: windows.DWORD,
    dwFlagsAndAttributes: windows.DWORD,
    hTemplateFile: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;

extern "kernel32" fn GetFileSizeEx(
    hFile: windows.HANDLE,
    lpFileSize: *i64,
) callconv(.winapi) c_int;

extern "kernel32" fn CreateFileMappingW(
    hFile: windows.HANDLE,
    lpFileMappingAttributes: ?*anyopaque,
    flProtect: windows.DWORD,
    dwMaximumSizeHigh: windows.DWORD,
    dwMaximumSizeLow: windows.DWORD,
    lpName: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;

extern "kernel32" fn MapViewOfFile(
    hFileMappingObject: windows.HANDLE,
    dwDesiredAccess: windows.DWORD,
    dwFileOffsetHigh: windows.DWORD,
    dwFileOffsetLow: windows.DWORD,
    dwNumberOfBytesToMap: usize,
) callconv(.winapi) ?[*]u8;

extern "kernel32" fn UnmapViewOfFile(
    lpBaseAddress: [*c]const u8,
) callconv(.winapi) c_int;
