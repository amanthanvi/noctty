pub const font_regular = @embedFile("res/FiraCode-Regular.ttf");

/// Exercise the Windows view failure path without exhausting system memory.
pub threadlocal var map_view_error: ?@import("std").os.windows.Win32Error = null;
