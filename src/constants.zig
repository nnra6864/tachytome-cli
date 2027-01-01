//! Numbers shared across the daemon. Values come from doc/DESIGN.md.

/// Version written to `daemon.json`, bumped when its format changes.
pub const status_version: u32 = 1;

/// Default TCP port of the daemon.
pub const default_port: u16 = 23800;

/// Seconds between rewrites of `daemon.json`.
pub const beat_interval_s: i64 = 2;

/// A daemon whose `beat` is older than this many seconds is not running.
pub const beat_stale_s: i64 = 10;

/// How often the main loop wakes up to check for work and for a stop request.
pub const tick_ms: i64 = 250;

/// The log is rotated to `daemon.log.1` when it grows past this.
pub const log_max_bytes: u64 = 1024 * 1024;

/// Folder name inside the state dir.
pub const state_dir_name = "tachytome";

/// Folder of the daemon's files inside the state dir.
pub const daemon_dir_name = "daemon";

/// File held locked while a daemon runs.
pub const lock_name = "lock";

/// Requests jobs are being made of, until those are in the saved queue.
pub const making_dir_name = "making";

/// What became of them.
pub const answers_dir_name = "answers";

/// Files the engine joined and downloaded, `engine.lua` names the folders too.
pub const made_dir_names = [_][]const u8{ "joins", "downloads" };

/// One of them nobody uses is deleted once it's this old.
pub const made_keep_s: i64 = 10 * 60;

/// How often an answer says how far its download is.
pub const download_tell_ms: i64 = 1000;

/// Jobs made at once, each runs a few ffprobes, and as many questions of UIs beside them.
pub const makings_max: usize = 4;

/// How often old answers, joins and downloads are looked for.
pub const answers_sweep_ms: i64 = 60 * 1000;

/// An answer is deleted after this long.
pub const answer_keep_s: i64 = 10 * 60;

/// Status file read by Tachytome.
pub const status_name = "daemon.json";

/// Pairing file read by Tachytome.
pub const pairing_name = "pairing.json";

/// Whether remote is on, see switch_file.zig.
pub const remote_name = "remote.json";

/// Whether this machine is paused.
pub const pause_name = "pause.json";

/// Whether this machine hands the jobs of its hosts on to its own devices.
pub const farm_name = "farm.json";

/// In the state dir itself, shared with Tachytome: the device list.
pub const device_list_name = "device_list.json";

/// Version of the device list's format.
pub const device_list_version: u32 = 1;

/// The device list is not trusted past this size.
pub const device_list_max_bytes: usize = 1024 * 1024;

/// In the state dir itself, shared with Tachytome: the firewall rule that was added, or not to ask.
pub const firewall_name = "firewall";

/// How long `tachytome add` waits for the other machine.
pub const add_wait_ms: i64 = 30_000;

/// How many numbers `tachytome add` puts behind a name that is taken before it gives up.
pub const add_name_tries: usize = 50;

/// Version of the files `switch_file` reads.
pub const switch_version: u32 = 1;

/// Where this program was downloaded from, see source.zig.
pub const source_name = "source.json";

/// Version of the source file format.
pub const source_version: u32 = 1;

/// Where updates come from until something else is stored.
pub const default_source = "https://github.com/nnra6864/tachytome-cli";

/// The download of an update, in the daemon folder.
pub const update_name = "update.new";

/// This install's id, see `peer_id_length`.
pub const id_name = "id.json";

/// Version of the id file format.
pub const id_version: u32 = 1;

/// Length of the random id an install tells its peers when pairing.
pub const peer_id_length = 16;

/// Folder of the paired devices' key files inside the daemon folder.
pub const keys_dir_name = "keys";

/// Extension of a key file, `<name>.json`.
pub const key_extension = ".json";

/// Version of the key file format.
pub const key_version: u32 = 1;

/// Version of the pairing file format.
pub const pairing_version: u32 = 1;

/// Log file, rotated to `log_old_name`.
pub const log_name = "daemon.log";

/// The previous log file.
pub const log_old_name = "daemon.log.1";

/// Folder Lua drops request files into.
pub const in_dir_name = "in";

/// Folder of one file per live client, named by pid.
pub const clients_dir_name = "clients";

/// Request files end with this, anything else in `in/` is a temp name and is never read.
pub const request_ext = ".json";

/// Version every request carries.
pub const request_version: u32 = 1;

/// Larger request files are logged and deleted unread.
pub const request_max_bytes: usize = 8 * 1024 * 1024;

/// The queue file Tachytome reads.
pub const queue_name = "queue.json";

/// Where a `queue.json` that can't be read, or only in part, is kept instead of being overwritten.
pub const queue_bad_name = "queue.json.bad";

/// Version written to `queue.json`.
pub const queue_version: u32 = 1;

/// The queue file is not trusted past this size.
pub const queue_max_bytes: usize = 64 * 1024 * 1024;

/// Devices file Tachytome reads.
pub const devices_name = "devices.json";

/// The devices file is not trusted past this size.
pub const devices_max_bytes: usize = 4 * 1024 * 1024;

/// Version written to `devices.json`.
pub const devices_version: u32 = 1;

/// The file `tachytome set` writes, see options.zig.
pub const options_name = "options.json";

/// Version written to `options.json`.
pub const options_version: u32 = 1;

/// The renders other machines gave this one, for the panel of `tachytome`.
pub const guest_list_name = "guests.json";

/// Version written to `guests.json`.
pub const guest_list_version: u32 = 1;

/// `guests.json` isn't written more often than this.
pub const guest_list_interval_ms: i64 = 1000;

/// Name of the device that is this machine.
pub const local_device_name = "local";

/// A client whose file was not touched for this long is gone.
pub const client_stale_ms: i64 = 15 * 1000;

/// How often the client files are checked.
pub const clients_check_interval_ms: i64 = 1000;

/// The wall clock going ahead by more than this between two ticks means the machine slept or the time was set.
pub const clock_jump_ms: i64 = 1000;

/// With `--exit-when-idle`, the daemon exits after this long with no client and no job.
pub const idle_exit_ms: i64 = 60 * 1000;

/// Lines of the log `tachytome` shows of a daemon that already ran.
pub const attach_lines: usize = 100;

/// The panel of `tachytome` keeps this much of the log.
pub const panel_log_max_bytes: usize = 64 * 1024;

/// How often the panel reads what the devices and the renders do.
pub const panel_refresh_ms: i64 = 1000;

/// After the user did something it reads that every tick for this long.
pub const panel_eager_ms: i64 = 1500;

/// Ctrl+C stops a rendering daemon when it's pressed again within this long.
pub const attach_again_ms: i64 = 10 * 1000;

/// A daemon whose `beat` is old for this long is gone.
pub const attach_gone_ms: i64 = 5 * 1000;

/// An attached terminal stops waiting for a daemon that didn't stop this long after it was asked to.
pub const attach_stop_ms: i64 = 10 * 1000;

/// Default of the `grace` option of Tachytome, until a `devices` request says otherwise.
pub const default_grace_s: u32 = 60;

/// The ffmpeg program `local` uses until a client says which one it builds commands for.
pub const default_ffmpeg = "ffmpeg";

/// How often the mtime of the ffmpeg program is checked.
pub const ffmpeg_recheck_ms: i64 = 30 * 1000;

/// `-version`, `-encoders` and `-bsfs` are killed after this long.
pub const probe_timeout_s: i64 = 30;

/// The one frame test of a hardware encoder is killed after this long.
pub const hardware_test_timeout_s: i64 = 10;

/// Output of a probe command is not trusted past this size.
pub const probe_output_max_bytes: usize = 1024 * 1024;

/// Folder of one live status file per job, `jobs/<id>.json`.
pub const jobs_dir_name = "jobs";

/// Status files in `jobs/` end with this.
pub const job_file_ext = ".json";

/// The last this many bytes of ffmpeg's stderr are kept for a failed job's `log`.
pub const log_tail_max_bytes: usize = 64 * 1024;

/// A `-progress` block past this size is dropped, ffmpeg's are a few hundred bytes.
pub const progress_block_max_bytes: usize = 16 * 1024;

/// `error` of a job that no device in the list can render.
pub const encoder_error = "encoder";

/// `error` of a job whose ffmpeg failed.
pub const ffmpeg_error = "ffmpeg";

/// `error` of a job whose ffmpeg could not be started.
pub const spawn_error = "spawn";

/// After killing a leftover ffmpeg on start, it is given this long to go away.
pub const orphan_kill_wait_ms: i64 = 5000;

/// How often a leftover ffmpeg is checked while waiting for it to go away.
pub const orphan_check_ms: i64 = 50;

/// How often a probe command checks whether the daemon is stopping.
pub const probe_stop_check_ms: i64 = 100;

/// More than this of a program Tachytome's Lua runs is an error. Listing the packets of a long file takes some.
pub const script_output_max_bytes: usize = 64 * 1024 * 1024;

/// Newest wire protocol this version speaks. Two daemons use the older one of theirs, new fields and message types
/// need no new version, only what an older one would get wrong.
pub const protocol_version: u16 = 1;

/// Oldest wire protocol this version still speaks. Raise it only with a breaking change.
pub const oldest_protocol_version: u16 = 1;

/// Written first on every connection, followed by the version as `u16` LE.
pub const wire_magic = "tachytome";

/// Largest plaintext of one frame: a 1 MiB file chunk plus its small header.
pub const frame_max_bytes: usize = 1024 * 1024 + 64;

/// The `u8` after the hello of a connection that runs a session.
pub const session_kind: u8 = 0;

/// The `u8` after the hello of a connection that pairs.
pub const pair_kind: u8 = 1;

/// The `u8` after the hello of a connection that asks to pair, without a code.
pub const ask_kind: u8 = 2;

/// Hashed in front of a key into the id that names it when a session starts.
pub const key_id_label = "tachytome key id";

/// Length of that id.
pub const key_id_length = 16;

/// Starts the prologue of a session's handshake.
pub const session_prologue_label = "tachytome session";

/// CPace's channel identifier for pairing.
pub const pair_ci = "tachytome pair";

/// Length of the random CPace session id the host sends when pairing.
pub const pair_sid_length = 16;

/// Hashed in front of the CPace ISK into the key that seals the PSK.
pub const pair_psk_label = "tachytome psk";

/// Longest device name, in bytes.
pub const name_max_bytes = 63;

/// Environment variable that overrides `default_port`.
pub const port_env = "TACHYTOME_PORT";

/// Set in the container image, which is updated as a whole.
pub const container_env = "TACHYTOME_IN_CONTAINER";

/// Digits of a pairing code.
pub const pair_code_digits = 6;

/// How long a pairing window stays open.
pub const pair_window_s: i64 = 2 * 60;

/// Digits of the number both machines show for a pairing request.
pub const ask_number_digits = 6;

/// Length of the random id of a pairing request.
pub const ask_id_length = 8;

/// Both users have this long to answer a pairing request.
pub const ask_window_s: i64 = 2 * 60;

/// A connection that closes this close to the end of a request ran out of time, not away.
pub const ask_end_slack_ms: i64 = 2 * 1000;

/// After a no here, requests from others are refused for this long.
pub const ask_refuse_s: i64 = 30;

/// Hashed in front of a pairing request's commitment.
pub const ask_commit_label = "tachytome request commit";

/// Hashed in front of a pairing request's transcript.
pub const ask_transcript_label = "tachytome request";

/// Hashed in front of the transcript into the number.
pub const ask_number_label = "tachytome request number";

/// Hashed in front of the shared secret into the key that seals the PSK.
pub const ask_key_label = "tachytome request key";

/// The host gives up connecting to a device after this long.
pub const pair_connect_timeout_s: i64 = 10;

/// Either side gives up on a pairing exchange after this long.
pub const pair_timeout_s: i64 = 10;

/// The listener has at most this many connections that haven't paired or opened their session yet.
pub const pending_max = 32;

/// So many of them can come from one address.
pub const pending_per_address_max = 8;

/// A listener that could not open its port tries again after this long.
pub const listen_retry_ms: i64 = 5 * 1000;

/// After an accept that failed for a reason other than the peer, the listener waits this long.
pub const accept_retry_ms: i64 = 1000;

/// Longest `address` of a `pair` request, a host name and a port.
pub const address_max_bytes = 255 + ":65535".len;

/// How often `tachytome pair` looks at the daemon's files.
pub const pair_poll_ms: i64 = 250;

/// How long `tachytome pair` waits for the daemon it started, and then for the window it asked for.
pub const pair_start_wait_ms: i64 = 5 * 1000;

/// Connecting to a device gets this long, and so does opening the session after it.
pub const dial_timeout_s: i64 = 10;

/// The same for a device with several addresses, where the next one is waiting.
pub const dial_next_timeout_s: i64 = 4;

/// Waits between attempts to reach a device, the last one repeats.
pub const redial_backoff_ms = [_]i64{ 1000, 2000, 4000, 5000 };

/// A side that heard nothing for this long sends a ping.
pub const ping_after_ms: i64 = 5 * 1000;

/// A connection without any frame for this long is dropped.
pub const drop_after_ms: i64 = 15 * 1000;

/// After telling the peer to forget the key, it gets this long to close the connection.
pub const unpair_wait_ms: i64 = 5 * 1000;

/// Files move between a host and a device in pieces of this size.
pub const chunk_max_bytes: usize = 1024 * 1024;

/// A sender waits once this much of a file is on its way and not confirmed yet.
pub const transfer_window_bytes: u64 = 4 * chunk_max_bytes;

/// Longest id of a job that can go to a device, a UUID is 36.
pub const job_id_max_bytes = 48;

/// Longest file extension a device takes over from the host's file names, the dot included.
pub const extension_max_bytes = 16;

/// Folder of one folder per job that hosts gave this machine.
pub const work_dir_name = "work";

/// What is known about such a job, in its folder.
pub const guest_file_name = "job.json";

/// Version of that file.
pub const guest_version: u32 = 1;

/// That file is not trusted past this size.
pub const guest_max_bytes: usize = 2 * 1024 * 1024;

/// A device deletes a finished job that no host asked about for this long.
pub const guest_keep_s: i64 = 7 * 24 * 60 * 60;

/// `error` of a job whose `args` name files or URLs only this machine should open.
pub const args_error = "args";

/// `error` of a job whose input or output could not be moved.
pub const transfer_error = "transfer";

/// `error` of a job that only devices which stayed offline could render.
pub const unreachable_error = "unreachable";

/// `error` of a device that took another job in the meantime, the host puts the job back in line.
pub const busy_error = "busy";

/// In the state dir itself, the totals Tachytome shows.
pub const stats_name = "stats.json";

/// Version of it this daemon can add to.
pub const stats_version: u32 = 2;

/// The stats file is not trusted past this size.
pub const stats_max_bytes: usize = 64 * 1024 * 1024;

/// The sources that wait to be trashed, and the last ones that were.
pub const trash_name = "trash.json";

/// Version written to `trash.json`.
pub const trash_version: u32 = 1;

/// The trash file is not trusted past this size.
pub const trash_max_bytes: usize = 16 * 1024 * 1024;

/// How many of the last trashed files `trash.json` keeps, so every client sees them.
pub const trash_past_max: usize = 32;

/// How often it is checked whether a source is still needed.
pub const trash_check_ms: i64 = 1000;

/// Nothing is trashed for this long after the start, a player that runs already finds the daemon within 5 s.
pub const trash_start_ms: i64 = 10 * 1000;

/// The program that trashes a file is killed after this long, it may copy to another drive.
pub const trash_timeout_s: i64 = 30 * 60;

/// A client file is not trusted past this size.
pub const client_max_bytes: usize = 4 * 1024 * 1024;

/// Queue files of the mpvs themselves in the state dir start and end with these.
pub const mpv_queue_prefix = "queue-";
pub const mpv_queue_ext = ".json";

/// `error` of a job whose output could not be moved, its temp output stays and `retry` tries only that again.
pub const move_error = "move";

/// `error` of a job whose temp output is gone before it was moved.
pub const gone_error = "gone";
