//! Numbers shared across the daemon. Values come from doc/DESIGN.md.

/// Version written to `daemon.json`, bumped when its format changes.
pub const status_version: u32 = 1;

/// Default TCP port of the daemon.
pub const default_port: u16 = 47231;

/// Seconds between rewrites of `daemon.json`.
pub const beat_interval_s: i64 = 2;

/// How often the main loop wakes up to check for work and for a stop request.
pub const tick_ms: i64 = 250;

/// The log is rotated to `daemon.log.1` at startup when it is larger than this.
pub const log_max_bytes: u64 = 1024 * 1024;

/// Folder name inside the state dir.
pub const state_dir_name = "tachytome";

/// Folder of the daemon's files inside the state dir.
pub const daemon_dir_name = "daemon";

/// File held locked while a daemon runs.
pub const lock_name = "lock";

/// Status file read by Tachytome.
pub const status_name = "daemon.json";

/// Log file, rotated to `log_old_name`.
pub const log_name = "daemon.log";

/// The previous log file.
pub const log_old_name = "daemon.log.1";
