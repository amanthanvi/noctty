//! Windows SDK 10.0.26100 WinRT ABI used by the Acrylic scene.
//! Unused methods occupy pointer slots; only called methods have signatures.
const std = @import("std");
pub const HRESULT = i32;
pub const GUID = std.os.windows.GUID;
pub const Unknown = extern struct { vtbl: *const UnknownVtbl };
pub const UnknownVtbl = extern struct {
    QueryInterface: *const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
    AddRef: *const fn (*anyopaque) callconv(.winapi) u32,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
};
const Inspectable = extern struct { unknown: UnknownVtbl, reserved: [3]*const anyopaque };

pub const IXamlReaderStatics = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{9891C6BD-534F-4955-B85A-8A8DC0DCA602}");
    pub const VTable = extern struct {
        base: Inspectable,
        Load: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IXamlReaderStatics SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IXamlReaderStatics.VTable, "Load"));
}

pub const IWindowsXamlManagerStatics = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{28258A12-7D82-505B-B210-712B04A58882}");
    pub const VTable = extern struct {
        base: Inspectable,
        InitializeForCurrentThread: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IWindowsXamlManagerStatics SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IWindowsXamlManagerStatics.VTable, "InitializeForCurrentThread"));
}

pub const IDesktopWindowXamlSource = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{D585BFE1-00FF-51BE-BA1D-A1329956EA0A}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_Content: *const anyopaque,
        put_Content: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IDesktopWindowXamlSource SDK slots" {
    try std.testing.expectEqual(@as(usize, 7 * @sizeOf(usize)), @offsetOf(IDesktopWindowXamlSource.VTable, "put_Content"));
}

pub const IImage = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{495B7402-9AF3-4E50-AA90-03388F3086D2}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_Source: *const anyopaque,
        put_Source: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IImage SDK slots" {
    try std.testing.expectEqual(@as(usize, 7 * @sizeOf(usize)), @offsetOf(IImage.VTable, "put_Source"));
}

pub const IPanel = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{A50A4BBD-8361-469C-90DA-E9A40C7474DF}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_Children: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
        get_Background: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
        put_Background: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IPanel SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IPanel.VTable, "get_Children"));
    try std.testing.expectEqual(@as(usize, 7 * @sizeOf(usize)), @offsetOf(IPanel.VTable, "get_Background"));
    try std.testing.expectEqual(@as(usize, 8 * @sizeOf(usize)), @offsetOf(IPanel.VTable, "put_Background"));
}

pub const ICanvasStatics = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{40CE5C46-2962-446F-AAFB-4CDC486939C9}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_LeftProperty: *const anyopaque,
        GetLeft: *const anyopaque,
        SetLeft: *const fn (*anyopaque, ?*anyopaque, f64) callconv(.winapi) HRESULT,
        get_TopProperty: *const anyopaque,
        GetTop: *const anyopaque,
        SetTop: *const fn (*anyopaque, ?*anyopaque, f64) callconv(.winapi) HRESULT,
    };
};
test "ICanvasStatics SDK slots" {
    try std.testing.expectEqual(@as(usize, 8 * @sizeOf(usize)), @offsetOf(ICanvasStatics.VTable, "SetLeft"));
    try std.testing.expectEqual(@as(usize, 11 * @sizeOf(usize)), @offsetOf(ICanvasStatics.VTable, "SetTop"));
}

pub const IWriteableBitmapFactory = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{5563EBB1-3EF2-42C5-9C6D-1CF5DCC041FF}");
    pub const VTable = extern struct {
        base: Inspectable,
        CreateInstanceWithDimensions: *const fn (*anyopaque, i32, i32, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IWriteableBitmapFactory SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IWriteableBitmapFactory.VTable, "CreateInstanceWithDimensions"));
}

pub const IWriteableBitmap = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{BF0B7E6F-DF7C-4A85-8413-A1216285835C}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_PixelBuffer: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
        Invalidate: *const fn (*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IWriteableBitmap SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IWriteableBitmap.VTable, "get_PixelBuffer"));
    try std.testing.expectEqual(@as(usize, 7 * @sizeOf(usize)), @offsetOf(IWriteableBitmap.VTable, "Invalidate"));
}

pub const IFrameworkElement = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{A391D09B-4A99-4B7C-9D8D-6FA5D01F6FBF}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_Triggers: *const anyopaque,
        get_Resources: *const anyopaque,
        put_Resources: *const anyopaque,
        get_Tag: *const anyopaque,
        put_Tag: *const anyopaque,
        get_Language: *const anyopaque,
        put_Language: *const anyopaque,
        get_ActualWidth: *const anyopaque,
        get_ActualHeight: *const anyopaque,
        get_Width: *const anyopaque,
        put_Width: *const fn (*anyopaque, f64) callconv(.winapi) HRESULT,
        get_Height: *const anyopaque,
        put_Height: *const fn (*anyopaque, f64) callconv(.winapi) HRESULT,
        get_MinWidth: *const anyopaque,
        put_MinWidth: *const anyopaque,
        get_MaxWidth: *const anyopaque,
        put_MaxWidth: *const anyopaque,
        get_MinHeight: *const anyopaque,
        put_MinHeight: *const anyopaque,
        get_MaxHeight: *const anyopaque,
        put_MaxHeight: *const anyopaque,
        get_HorizontalAlignment: *const anyopaque,
        put_HorizontalAlignment: *const anyopaque,
        get_VerticalAlignment: *const anyopaque,
        put_VerticalAlignment: *const anyopaque,
        get_Margin: *const anyopaque,
        put_Margin: *const anyopaque,
        get_Name: *const anyopaque,
        put_Name: *const anyopaque,
        get_BaseUri: *const anyopaque,
        get_DataContext: *const anyopaque,
        put_DataContext: *const anyopaque,
        get_Style: *const anyopaque,
        put_Style: *const anyopaque,
        get_Parent: *const anyopaque,
        get_FlowDirection: *const anyopaque,
        put_FlowDirection: *const anyopaque,
        add_Loaded: *const anyopaque,
        remove_Loaded: *const anyopaque,
        add_Unloaded: *const anyopaque,
        remove_Unloaded: *const anyopaque,
        add_SizeChanged: *const anyopaque,
        remove_SizeChanged: *const anyopaque,
        add_LayoutUpdated: *const anyopaque,
        remove_LayoutUpdated: *const anyopaque,
        FindName: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IFrameworkElement SDK slots" {
    try std.testing.expectEqual(@as(usize, 16 * @sizeOf(usize)), @offsetOf(IFrameworkElement.VTable, "put_Width"));
    try std.testing.expectEqual(@as(usize, 18 * @sizeOf(usize)), @offsetOf(IFrameworkElement.VTable, "put_Height"));
    try std.testing.expectEqual(@as(usize, 51 * @sizeOf(usize)), @offsetOf(IFrameworkElement.VTable, "FindName"));
}

pub const IFrameworkElement2 = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{F19104BE-422A-4904-A52F-EE72010429E5}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_RequestedTheme: *const anyopaque,
        put_RequestedTheme: *const fn (*anyopaque, i32) callconv(.winapi) HRESULT,
    };
};
test "IFrameworkElement2 SDK slots" {
    try std.testing.expectEqual(@as(usize, 7 * @sizeOf(usize)), @offsetOf(IFrameworkElement2.VTable, "put_RequestedTheme"));
}

pub const IUIElement = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{676D0BE9-B65C-41C6-BA40-58CF87F201C1}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_DesiredSize: *const anyopaque,
        get_AllowDrop: *const anyopaque,
        put_AllowDrop: *const anyopaque,
        get_Opacity: *const anyopaque,
        put_Opacity: *const anyopaque,
        get_Clip: *const anyopaque,
        put_Clip: *const anyopaque,
        get_RenderTransform: *const anyopaque,
        put_RenderTransform: *const anyopaque,
        get_Projection: *const anyopaque,
        put_Projection: *const anyopaque,
        get_RenderTransformOrigin: *const anyopaque,
        put_RenderTransformOrigin: *const anyopaque,
        get_IsHitTestVisible: *const anyopaque,
        put_IsHitTestVisible: *const anyopaque,
        get_Visibility: *const anyopaque,
        put_Visibility: *const fn (*anyopaque, i32) callconv(.winapi) HRESULT,
    };
};
test "IUIElement SDK slots" {
    try std.testing.expectEqual(@as(usize, 22 * @sizeOf(usize)), @offsetOf(IUIElement.VTable, "put_Visibility"));
}

pub const IAcrylicBrush = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{79BBCF4E-CD66-4F1B-A8B6-CD6D2977C18D}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_BackgroundSource: *const fn (*anyopaque, *i32) callconv(.winapi) HRESULT,
        put_BackgroundSource: *const anyopaque,
        get_TintColor: *const anyopaque,
        put_TintColor: *const anyopaque,
        get_TintOpacity: *const fn (*anyopaque, *f64) callconv(.winapi) HRESULT,
    };
};
test "IAcrylicBrush SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IAcrylicBrush.VTable, "get_BackgroundSource"));
    try std.testing.expectEqual(@as(usize, 10 * @sizeOf(usize)), @offsetOf(IAcrylicBrush.VTable, "get_TintOpacity"));
}

pub const IAcrylicBrush2 = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{C9645383-B19E-5AC0-86FF-3D90506DBCDA}");
    pub const VTable = extern struct {
        base: Inspectable,
        get_TintLuminosityOpacity: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IAcrylicBrush2 SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IAcrylicBrush2.VTable, "get_TintLuminosityOpacity"));
}
pub const XamlSourceNative = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{3cbcf1bf-2f76-4e9c-96ab-e84b37972554}");
    pub const VTable = extern struct {
        base: UnknownVtbl,
        AttachToWindow: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
        get_WindowHandle: *const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
pub const SwapChainPanelNative = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{f92f19d2-3ade-45a6-a20c-f6f1ea90554b}");
    pub const VTable = extern struct {
        base: UnknownVtbl,
        SetSwapChain: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };
};
pub const Closable = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{30d5a829-7fa4-4026-83bb-d75bae4ea99e}");
    pub const VTable = extern struct { base: Inspectable, Close: *const fn (*anyopaque) callconv(.winapi) HRESULT };
};
pub const BufferByteAccess = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{905a0fef-bc53-11df-8c49-001e4fc686da}");
    pub const VTable = extern struct { base: UnknownVtbl, Buffer: *const fn (*anyopaque, *?[*]u8) callconv(.winapi) HRESULT };
};
pub const Buffer = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{905a0fe0-bc53-11df-8c49-001e4fc686da}");
    pub const VTable = extern struct { base: Inspectable, get_Capacity: *const fn (*anyopaque, *u32) callconv(.winapi) HRESULT };
};
// get_Children returns IVector<UIElement> directly; no IID query is needed.
pub const Children = extern struct {
    vtbl: *const VTable,
    pub const VTable = extern struct {
        base: Inspectable,
        GetAt: *const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT,
        get_Size: *const anyopaque,
        GetView: *const anyopaque,
        IndexOf: *const fn (*anyopaque, ?*anyopaque, *u32, *bool) callconv(.winapi) HRESULT,
        SetAt: *const anyopaque,
        InsertAt: *const anyopaque,
        RemoveAt: *const fn (*anyopaque, u32) callconv(.winapi) HRESULT,
        Append: *const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT,
    };
};

pub const IDesktopWindowXamlSourceFactory = extern struct {
    vtbl: *const VTable,
    pub const iid = GUID.parse("{5cd61dc0-2561-56e1-8e75-6e44173805e3}");
    pub const VTable = extern struct {
        base: Inspectable,
        CreateInstance: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT,
    };
};
test "IDesktopWindowXamlSourceFactory SDK slots" {
    try std.testing.expectEqual(@as(usize, 6 * @sizeOf(usize)), @offsetOf(IDesktopWindowXamlSourceFactory.VTable, "CreateInstance"));
}
