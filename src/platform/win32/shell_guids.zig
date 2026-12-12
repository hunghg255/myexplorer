//! COM class and interface ids for core/shell (VeloFiles' os-shell), and
//! the vtable slots we call. Every GUID was checked against the Windows
//! SDK header named beside it; slots count IUnknown's three methods.
const com = @import("com.zig");
const G = com.GUID.parse;

// unknwn.h / objidl.h / oleidl.h / servprov.h / oaidl.h
pub const IID_IUnknown = G("00000000-0000-0000-C000-000000000046"); // unknwn.h
pub const IID_IClassFactory = G("00000001-0000-0000-C000-000000000046"); // unknwn.h
pub const IID_IEnumFORMATETC = G("00000103-0000-0000-C000-000000000046"); // objidl.h
pub const IID_IPersistFile = G("0000010B-0000-0000-C000-000000000046"); // objidl.h
pub const IID_IDataObject = G("0000010E-0000-0000-C000-000000000046"); // objidl.h
pub const IID_IOleWindow = G("00000114-0000-0000-C000-000000000046"); // oleidl.h
pub const IID_IDropSource = G("00000121-0000-0000-C000-000000000046"); // oleidl.h
pub const IID_IDispatch = G("00020400-0000-0000-C000-000000000046"); // oaidl.h
pub const IID_IServiceProvider = G("6D5140C1-7436-11CE-8034-00AA006009FA"); // servprov.h
// Interfaces a hand-made object must not claim (callers would marshal through them).
pub const IID_IMarshal = G("00000003-0000-0000-C000-000000000046"); // objidl.h
pub const IID_IAgileObject = G("94EA2B94-E9CC-49E0-C0FF-EE64CA8F5B90"); // objidl.h

// shobjidl_core.h
pub const IID_IShellFolder = G("000214E6-0000-0000-C000-000000000046");
pub const IID_IShellView = G("000214E3-0000-0000-C000-000000000046");
pub const IID_IContextMenu = G("000214E4-0000-0000-C000-000000000046");
pub const IID_IContextMenu2 = G("000214F4-0000-0000-C000-000000000046");
pub const IID_IContextMenu3 = G("BCFCE0A0-EC17-11D0-8D10-00A0C90F2719");
pub const IID_IShellLinkW = G("000214F9-0000-0000-C000-000000000046");
pub const CLSID_ShellLink = G("00021401-0000-0000-C000-000000000046");
pub const IID_IExplorerCommand = G("A08CE4D0-FA25-44AB-B57C-C7B1C323E0B9");
pub const IID_IEnumExplorerCommand = G("A88826F8-186F-4987-AADE-EA0CEF8FBFE8");
pub const IID_IShellItem = G("43826D1E-E718-42EE-BC55-A1E261C37BFE");
pub const IID_IShellItemArray = G("B63EA76D-1F85-456F-A19C-48159EFA858B");
pub const IID_IEnumShellItems = G("70629033-E363-4A28-A567-0DB78006E6D7");
pub const IID_IShellItemImageFactory = G("BCC18B79-BA16-442F-80C4-8A59C30C463B");
pub const CLSID_FileOperation = G("3AD05575-8857-4850-9277-11B85BDB8E09");
pub const IID_IFileOperation = G("947AAB5F-0A5C-4C13-B4D6-4BF7836FC9F8");
pub const IID_IFileOperationProgressSink = G("04B0F1A7-9490-44BC-96E1-4296A31252E2");
pub const CLSID_FileOpenDialog = G("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7");
pub const IID_IFileOpenDialog = G("D57C7288-D4AD-4768-BE02-9D969532D960");
pub const IID_IFolderView = G("CDE725B0-CCC9-4519-917E-325D72FAB4CE");
// shlguid.h
pub const BHID_EnumItems = G("94F60519-2850-4924-AA5A-D15E84868039");
// shlwapi.h
pub const IID_IQueryAssociations = G("C46CA590-3C3F-11D2-BEE6-0000F805CA57");
// exdisp.h
pub const CLSID_ShellWindows = G("9BA05972-F6A8-11CF-A442-00A0C90A8F39");
pub const IID_IShellWindows = G("85CB6900-4D95-11CF-960C-0080C7F4EE85");
pub const IID_IWebBrowser = G("EAB22AC1-30C1-11CF-A7EB-0000C05BAE0B");
pub const IID_IWebBrowserApp = G("0002DF05-0000-0000-C000-000000000046");
// wincodec.h (as myzig's wic.zig)
pub const CLSID_WICImagingFactory = G("CACAF262-9370-4615-A13B-9F5539DA4C0A");
pub const IID_IWICImagingFactory = G("EC5EC8A9-C395-4314-9C77-54D7A935FF70");
pub const GUID_WICPixelFormat32bppBGRA = G("6FDDC324-4E03-4BFE-B185-3D77768DC90F");

/// Vtable slots (index of the method, IUnknown being 0..2).
pub const slot = struct {
    // IShellFolder
    pub const sf_parse_display_name = 3;
    pub const sf_create_view_object = 8;
    pub const sf_get_ui_object_of = 10;
    // IContextMenu / 2 / 3
    pub const cm_query_context_menu = 3;
    pub const cm_invoke_command = 4;
    pub const cm_get_command_string = 5;
    pub const cm2_handle_menu_msg = 6;
    pub const cm3_handle_menu_msg2 = 7;
    // IExplorerCommand
    pub const ec_get_title = 3;
    pub const ec_get_icon = 4;
    pub const ec_get_state = 7;
    pub const ec_invoke = 8;
    pub const ec_get_flags = 9;
    pub const ec_enum_sub_commands = 10;
    // IEnumExplorerCommand / IEnumShellItems
    pub const enum_next = 3;
    // IShellItem
    pub const si_bind_to_handler = 3;
    pub const si_get_display_name = 5;
    // IShellItemImageFactory
    pub const sif_get_image = 3;
    // IShellLinkW / IPersistFile
    pub const sl_get_path = 3;
    pub const pf_load = 5;
    // IFileOperation
    pub const fo_advise = 3;
    pub const fo_unadvise = 4;
    pub const fo_set_operation_flags = 5;
    pub const fo_delete_item = 18;
    pub const fo_perform_operations = 21;
    pub const fo_get_any_operations_aborted = 22;
    // IFileOpenDialog (IModalWindow::Show, IFileDialog)
    pub const fd_show = 3;
    pub const fd_set_options = 9;
    pub const fd_get_options = 10;
    pub const fd_set_folder = 12;
    pub const fd_set_title = 17;
    pub const fd_get_result = 20;
    // IClassFactory
    pub const cf_create_instance = 3;
    // IShellWindows (IDispatch 3..6 first)
    pub const sw_register = 10;
    pub const sw_register_pending = 11;
    pub const sw_revoke = 12;
    pub const sw_on_navigate = 13;
};

test "GUIDs parse" {
    const std = @import("std");
    try std.testing.expectEqual(@as(u32, 0x000214E4), IID_IContextMenu.a);
    try std.testing.expectEqual(@as(u16, 0xEC17), IID_IContextMenu3.b);
    try std.testing.expect(!IID_IShellItem.eql(IID_IShellItemArray));
}
