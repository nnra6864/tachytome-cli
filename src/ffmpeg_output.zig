//! Reads the text ffmpeg prints for `-version`, `-encoders` and `-bsfs`, and builds the commands that test
//! hardware encoders. Nothing is run here.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// The first line of `-version`.
pub const Version = struct {
    /// The version as ffmpeg prints it: `7.1.1`, `n8.0.1`, `N-120000-gabc123`, `4.4.2-0ubuntu0.22.04.1`.
    text: []const u8,
    /// The release number, null for git builds and anything that does not start with one.
    major: ?u32,
};

/// An ffmpeg capability Tachytome asks about, found by a bitstream filter it needs.
pub const Feature = struct {
    name: []const u8,
    bsf: []const u8,
};

/// Every feature the daemon reports, a job's `needs.features` names these.
pub const features = [_]Feature{
    .{ .name = "setts", .bsf = "setts" },
};

/// The feature of an ffmpeg that can leave packets out, as `args` with cut-outs do. It is in the options of two
/// bitstream filters that FFmpeg 4.4 has without them, so their names don't tell.
pub const drop_feature = "drop";

/// The bitstream filter and option that leaves packets out.
pub const drop_packets: BsfOption = .{ .bsf = "noise", .option = "drop" };

/// The one that shortens a subtitle at a cut-out.
pub const set_duration: BsfOption = .{ .bsf = "setts", .option = "duration" };

/// An option of a bitstream filter, looked for in the output of `-h bsf=<bsf>`.
pub const BsfOption = struct {
    bsf: []const u8,
    option: []const u8,

    /// True when `help` lists the option.
    pub fn isIn(wanted: BsfOption, help: []const u8) bool {
        var lines = std.mem.splitScalar(u8, help, '\n');
        while (lines.next()) |line| {
            var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
            const flag = std.mem.cutPrefix(u8, tokens.next() orelse continue, "-") orelse continue;
            if (std.mem.eql(u8, flag, wanted.option)) return true;
        }
        return false;
    }
};

/// Encoders with these endings need hardware, so they are listed even where it is missing.
pub const hardware_suffixes = [_][]const u8{ "_nvenc", "_qsv", "_vaapi", "_amf", "_videotoolbox", "_mediacodec" };

const version_prefix = "ffmpeg version ";
const encoders_separator = "------";
const bsfs_header = "Bitstream filters:";
const encoder_flags_len = 6;
const test_size = "256x256";
const test_duration = "0.04";
const vaapi_suffix = "_vaapi";

/// Reads the version out of `-version` output, null when it is not ffmpeg's.
pub fn parseVersion(output: []const u8) ?Version {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const rest = std.mem.cutPrefix(u8, line, version_prefix) orelse continue;
        const end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
        if (end == 0) return null;
        return .{ .text = rest[0..end], .major = majorOf(rest[0..end]) };
    }
    return null;
}

fn majorOf(text: []const u8) ?u32 {
    const digits = if (std.mem.startsWith(u8, text, "n")) text[1..] else text;
    const end = std.mem.findScalar(u8, digits, '.') orelse return null;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
}

/// The encoder names in `-encoders` output, in the order ffmpeg lists them.
pub const EncoderIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    in_list: bool = false,

    pub fn init(output: []const u8) EncoderIterator {
        return .{ .lines = std.mem.splitScalar(u8, output, '\n') };
    }

    /// The next name, null at the end. Lines before the `------` separator are the legend and skipped.
    pub fn next(it: *EncoderIterator) ?[]const u8 {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!it.in_list) {
                it.in_list = std.mem.eql(u8, line, encoders_separator);
                continue;
            }
            if (encoderName(line)) |name| return name;
        }
        return null;
    }
};

fn encoderName(line: []const u8) ?[]const u8 {
    var tokens = std.mem.tokenizeAny(u8, line, " \t");
    const flags = tokens.next() orelse return null;
    if (flags.len != encoder_flags_len) return null;
    return tokens.next();
}

/// The filter names in `-bsfs` output.
pub const BsfIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    in_list: bool = false,

    pub fn init(output: []const u8) BsfIterator {
        return .{ .lines = std.mem.splitScalar(u8, output, '\n') };
    }

    /// The next name, null at the end.
    pub fn next(it: *BsfIterator) ?[]const u8 {
        while (it.lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!it.in_list) {
                it.in_list = std.mem.eql(u8, line, bsfs_header);
                continue;
            }
            if (line.len > 0) return line;
        }
        return null;
    }
};

/// True when `-bsfs` output lists `name`.
pub fn hasBsf(output: []const u8, name: []const u8) bool {
    var it = BsfIterator.init(output);
    while (it.next()) |bsf| {
        if (std.mem.eql(u8, bsf, name)) return true;
    }
    return false;
}

/// True for encoders that only work with the right hardware.
pub fn isHardware(encoder: []const u8) bool {
    for (hardware_suffixes) |suffix| {
        if (std.mem.endsWith(u8, encoder, suffix)) return true;
    }
    return false;
}

/// The command that encodes one tiny frame with `encoder` to nowhere. VAAPI needs a device and the frame
/// uploaded to it, the others take the frame as it is. The caller frees the slice, the strings are borrowed.
pub fn selfTestArgs(gpa: Allocator, program: []const u8, encoder: []const u8) Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(gpa);
    const vaapi = std.mem.endsWith(u8, encoder, vaapi_suffix);
    try args.appendSlice(gpa, &.{ program, "-hide_banner", "-v", "error" });
    if (vaapi) try args.appendSlice(gpa, &.{ "-init_hw_device", "vaapi=va", "-filter_hw_device", "va" });
    try args.appendSlice(gpa, &.{ "-f", "lavfi", "-i", "color=s=" ++ test_size ++ ":d=" ++ test_duration });
    if (vaapi) try args.appendSlice(gpa, &.{ "-vf", "format=nv12,hwupload" });
    try args.appendSlice(gpa, &.{ "-frames:v", "1", "-c:v", encoder, "-f", "null", "-" });
    return args.toOwnedSlice(gpa);
}

const real_9_1_version = @embedFile("testdata/ffmpeg_9_1_version.txt");
const real_9_1_encoders = @embedFile("testdata/ffmpeg_9_1_encoders.txt");
const real_9_1_bsfs = @embedFile("testdata/ffmpeg_9_1_bsfs.txt");
const made_7_1_version = @embedFile("testdata/ffmpeg_7_1_version.txt");
const made_7_1_encoders = @embedFile("testdata/ffmpeg_7_1_encoders.txt");
const made_7_1_bsfs = @embedFile("testdata/ffmpeg_7_1_bsfs.txt");
const made_8_0_version = @embedFile("testdata/ffmpeg_8_0_version.txt");
const made_8_0_encoders = @embedFile("testdata/ffmpeg_8_0_encoders.txt");

fn expectVersion(text: []const u8, major: ?u32, output: []const u8) !void {
    const version = parseVersion(output) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(text, version.text);
    try std.testing.expectEqual(major, version.major);
}

fn expectEncoders(output: []const u8, present: []const []const u8, absent: []const []const u8) !void {
    for (present) |name| try std.testing.expect(hasEncoder(output, name));
    for (absent) |name| try std.testing.expect(!hasEncoder(output, name));
}

fn hasEncoder(output: []const u8, name: []const u8) bool {
    var it = EncoderIterator.init(output);
    while (it.next()) |encoder| {
        if (std.mem.eql(u8, encoder, name)) return true;
    }
    return false;
}

fn countEncoders(output: []const u8) usize {
    var it = EncoderIterator.init(output);
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    return count;
}

test "the version and its major are read from real and typical first lines" {
    try expectVersion("n9.1", 9, real_9_1_version);
    try expectVersion("7.1.1", 7, made_7_1_version);
    try expectVersion("n8.0.1", 8, made_8_0_version);
    try expectVersion("4.4.2-0ubuntu0.22.04.1", 4, "ffmpeg version 4.4.2-0ubuntu0.22.04.1 Copyright (c) 2000-2021 the FFmpeg developers\nbuilt with gcc 11\n");
    try expectVersion("7.1.1-1ubuntu1", 7, "ffmpeg version 7.1.1-1ubuntu1 Copyright (c) 2000-2025 the FFmpeg developers\n");
    try expectVersion("n7.1", 7, "ffmpeg version n7.1 Copyright (c) 2000-2024 the FFmpeg developers\n");
}

test "a git build has a version text and no major" {
    try expectVersion("N-120000-gabc123", null, "ffmpeg version N-120000-gabc123 Copyright (c) 2000-2025 the FFmpeg developers\n");
    try expectVersion("2025-05-12-git-abc-full_build-www.gyan.dev", null, "ffmpeg version 2025-05-12-git-abc-full_build-www.gyan.dev Copyright (c) 2000-2025 the FFmpeg developers\n");
}

test "the version is found after other lines and with CRLF line ends" {
    try expectVersion("6.0", 6, "warning: something\r\nffmpeg version 6.0 Copyright (c) 2000-2023 the FFmpeg developers\r\nbuilt with gcc\r\n");
    try expectVersion("6.0", 6, "ffmpeg version 6.0\r\n");
    try expectVersion("6.0", 6, "ffmpeg version 6.0");
}

test "output that is not ffmpeg's has no version" {
    try std.testing.expectEqual(@as(?Version, null), parseVersion(""));
    try std.testing.expectEqual(@as(?Version, null), parseVersion("ffprobe version 7.1 Copyright\n"));
    try std.testing.expectEqual(@as(?Version, null), parseVersion("bash: ffmpeg: command not found\n"));
    try std.testing.expectEqual(@as(?Version, null), parseVersion("ffmpeg version \n"));
}

test "the real 9.1 encoders list skips the legend and keeps software and hardware names" {
    try expectEncoders(real_9_1_encoders, &.{ "libx264", "libsvtav1", "libaom-av1", "aac", "ass", "h264_nvenc", "av1_vaapi", "hevc_qsv", "h264_amf" }, &.{ "Encoders:", "=", "Video", "------", "V.....", "(codec" });
    try std.testing.expect(countEncoders(real_9_1_encoders) > 100);
}

test "the first and last encoder of the real 9.1 list are read" {
    var it = EncoderIterator.init(real_9_1_encoders);
    try std.testing.expectEqualStrings("a64multi", it.next().?);
    var last: []const u8 = "";
    while (it.next()) |name| last = name;
    try std.testing.expect(last.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, real_9_1_encoders, last) != null);
}

test "the 7.1 and 8.0 encoders lists are read" {
    try expectEncoders(made_7_1_encoders, &.{ "libx264", "libsvtav1", "h264_nvenc", "h264_vaapi", "aac", "mov_text" }, &.{ "av1_nvenc", "Encoders:", "------" });
    try expectEncoders(made_8_0_encoders, &.{ "libx264", "av1_nvenc", "h264_videotoolbox", "hevc_qsv", "libopus" }, &.{ "h264_vaapi", "=", "Subtitle" });
    try std.testing.expectEqual(@as(usize, 13), countEncoders(made_7_1_encoders));
}

test "encoders output with CRLF line ends is read" {
    try std.testing.expectEqual(@as(usize, 2), countEncoders("Encoders:\r\n V..... = Video\r\n ------\r\n V....D libx264  x\r\n A....D aac  y\r\n"));
}

test "text without the separator has no encoders" {
    try std.testing.expectEqual(@as(usize, 0), countEncoders(""));
    try std.testing.expectEqual(@as(usize, 0), countEncoders(" V....D libx264  x\n"));
    try std.testing.expectEqual(@as(usize, 0), countEncoders("Encoders:\n ------\n"));
}

test "the bsf names are read from real and typical output" {
    try std.testing.expect(hasBsf(real_9_1_bsfs, "setts"));
    try std.testing.expect(hasBsf(real_9_1_bsfs, "h264_mp4toannexb"));
    try std.testing.expect(hasBsf(real_9_1_bsfs, "aac_adtstoasc"));
    try std.testing.expect(!hasBsf(real_9_1_bsfs, "Bitstream filters:"));
    try std.testing.expect(!hasBsf(real_9_1_bsfs, "nope"));
    try std.testing.expect(!hasBsf(real_9_1_bsfs, ""));
    try std.testing.expect(hasBsf(made_7_1_bsfs, "setts"));
    try std.testing.expect(hasBsf("Bitstream filters:\r\naac_adtstoasc\r\nsetts\r\n", "setts"));
}

test "a list without setts, or without the header, has no setts" {
    try std.testing.expect(!hasBsf("Bitstream filters:\naac_adtstoasc\nnull\n", "setts"));
    try std.testing.expect(!hasBsf("setts\n", "setts"));
    try std.testing.expect(!hasBsf("", "setts"));
}

test "an option is found by its whole name in a bsf's help" {
    const help = "Bit stream filter noise\nnoise AVOptions:\n  -amount            <string>     ...VA...B..\r\n  -drop              <string>     ...VA...B..\r\n";
    try std.testing.expect(drop_packets.isIn(help));
    try std.testing.expect(!set_duration.isIn(help));
    try std.testing.expect(!drop_packets.isIn("noise AVOptions:\n  -amount  <string>\n  -dropamount  <int>  drop\n"));
    try std.testing.expect(!drop_packets.isIn(""));
}

test "every feature names a bsf the real 9.1 build has" {
    for (features) |feature| try std.testing.expect(hasBsf(real_9_1_bsfs, feature.bsf));
}

test "only names ending in a hardware API are hardware encoders" {
    for ([_][]const u8{ "h264_nvenc", "av1_qsv", "hevc_vaapi", "h264_amf", "hevc_videotoolbox", "h264_mediacodec" }) |name| try std.testing.expect(isHardware(name));
    for ([_][]const u8{ "libx264", "libsvtav1", "aac", "nvenc", "h264_nvenc_x", "vaapi", "" }) |name| try std.testing.expect(!isHardware(name));
}

fn expectArgs(expected: []const []const u8, program: []const u8, encoder: []const u8) !void {
    const gpa = std.testing.allocator;
    const args = try selfTestArgs(gpa, program, encoder);
    defer gpa.free(args);
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "the self test of a plain hardware encoder encodes one frame to nowhere" {
    try expectArgs(&.{ "ffmpeg", "-hide_banner", "-v", "error", "-f", "lavfi", "-i", "color=s=256x256:d=0.04", "-frames:v", "1", "-c:v", "h264_nvenc", "-f", "null", "-" }, "ffmpeg", "h264_nvenc");
}

test "the self test of a VAAPI encoder opens a device and uploads the frame" {
    try expectArgs(&.{ "/opt/ffmpeg", "-hide_banner", "-v", "error", "-init_hw_device", "vaapi=va", "-filter_hw_device", "va", "-f", "lavfi", "-i", "color=s=256x256:d=0.04", "-vf", "format=nv12,hwupload", "-frames:v", "1", "-c:v", "hevc_vaapi", "-f", "null", "-" }, "/opt/ffmpeg", "hevc_vaapi");
}
