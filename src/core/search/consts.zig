//! Names shared by core/search and the index service executable.
const build_options = @import("build_options");

/// The local pipe the service serves (one JSON line each way per connection).
pub const pipe_name = "\\\\.\\pipe\\myexplorer-index-v1";
pub const service_name = "MyExplorerIndexService";
pub const service_display_name = "MyExplorer Index Service";
pub const service_description = "Maintains a real-time NTFS MFT/USN file index for MyExplorer Quick Search.";
pub const service_exe_name = "MyExplorerIndexService.exe";
/// The service is installed to `%ProgramData%\<this>\<service_exe_name>`.
pub const program_data_dir = "MyExplorer";
/// Authenticated users read/write, LocalSystem and Administrators full access.
pub const pipe_sddl = "D:(A;;GRGW;;;AU)(A;;GA;;;SY)(A;;GA;;;BA)";
/// The app version, which the service reports as `service_version`.
pub const bundled_version: []const u8 = build_options.version;
