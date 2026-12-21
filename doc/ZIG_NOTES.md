# Zig 0.17 notes

Zig is pre-1.0 and its std changes between releases, so training data is often stale.

- **Read it before writing code.**
- **Append a line whenever you hit a Zig gotcha** (an API that moved, a compile error that surprised you, a build.zig quirk), 1-3 lines.
- Do not delete entries unless they are verified wrong.

## Where to look things up

- Toolchain: Zig 0.17.1 (`zig version`).
- Language reference: `doc/generated/zig/`, made by `./fetch-docs.sh`, one file per chapter.
- Zig std source: `zig env`, the `.std_dir` field.

## Gotchas

- **std.testing:** `refAllDeclsRecursive` no longer exists in 0.17; only the non-recursive `refAllDecls` is available.
- **Array repeat `**` is gone:** `"x" ** 10` now fails with a misleading "binary operator '*' has whitespace on one side" error; `*` and `||` do not repeat either, the precedence table has no `**`, and std never uses it. Repeat with `const arr: [N]T = @splat(value);` (`@splat` takes one argument; the length comes from the result type) or `@memset` on a runtime buffer.
- **No clock functions in `std.time`:** monotonic time is `std.Io.Timestamp.now(std.Options.debug_io, .awake).toMilliseconds()`. The `Clock` enum is `real`, `awake` (the monotonic one), `boot`, `cpu_process`, `cpu_thread` - there is no `monotonic` member.
- **`std.Thread.Mutex` is gone:** `std.atomic.Mutex` offers only `tryLock`/`unlock` (non-blocking); the blocking lock is `std.Io.Mutex.lock(m, io)`.
- **`{d}` prints `+` on positive signed integers only when a width is set:** from `std/Io/Writer.zig` (~line 1677, integer print): signed and positive -> `+` unless width is `null`/`0`. So `{d:>6}` of `i64` 0 gives `    +0` (and breaks fill/width math), while bare `{d}` omits the sign. Use unsigned types for non-negative values.
- **`std.Options.debug_io` works in all build modes** (verified incl. ReleaseFast; timestamps advance): it is std.debug's own statically initialised `Io.Threaded` singleton (`.init_single_threaded`, see `std/Io/Threaded.zig`). Its stderr mutex is real across threads, but it runs `async` inline and ignores cancels. The engine's real `Io` comes from `pub fn main(init: std.process.Init)` as `init.io` (a full `Io.Threaded` built by `std/start.zig`); tests use `std.testing.io`.
- **Two `Io`s, two stderr locks:** `std.debug.lockStderr`/`std.debug.print` always lock `debug_io`'s mutex, while `io.lockStderr` locks that `Io`'s own. The logger locks the engine `Io`, so a stray `std.debug.print` can interleave with log lines. Lock via the `Io` with `io.swapCancelProtection(.blocked)` around it, as std.debug does.
- **Stderr is Io-mediated:** plain `File.writeAll` is gone; use `std.debug.lockStderr(&buf)`, write via `stderr.file_writer.interface`, then `std.debug.unlockStderr()` - panic-safe, recursive, and the unlock flushes everything written (documented in std and verified with a 1000-byte line through a 256-byte buffer).
- **Optimize modes are lowercase:** `builtin.mode` compares against `.debug`/`.safe`/`.fast`/`.small` in 0.17 (the old `.Debug` etc. are deprecated type-level aliases).
- **Tests in imported files need a reference:** a `pub const foo = @import("foo.zig")` re-export is lazily analyzed, so `foo.zig`'s `test` blocks are silently never discovered or run. Put `test { _ = &foo; }` (or `refAllDecls`) in the module root. A "passing" suite may be running zero of your tests - check the summary counts.
- **Tests run in random order by default** (the runner takes a `--seed`): tests sharing globals must set all state they depend on and restore it with `defer`, never rely on file order.
- **`@intFromEnum` is deprecated:** the 0.17 language reference marks it "Deprecated. Use @backingInt or @bitCast instead." `@backingInt` converts enums, packed structs, and packed unions to their backing integer; the old name still compiles on 0.17.0 (verified).
- **`std.Io.Writer.Error` is only `error{WriteFailed}`:** sinks can still fail with `Allocator.Error` (e.g. `Writer.Allocating.toOwnedSlice`), so helpers that both write and allocate need a combined error set.
- **`std.Io.Writer.Allocating` exposes a public `writer` field:** `Allocating.init(allocator)`, pass `&allocating.writer`, finish with `toOwnedSlice()` (and `deinit` on error paths).
- **`std.fs` is a deprecated shim - the filesystem lives in `std.Io`:** `std/fs/Dir.zig` no longer exists; use `std.Io.Dir`/`std.Io.File`. Whole-file read: `std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(n))`; stdin: `std.Io.File.stdin().reader(io, &buf)` then `.interface`; buffered stdout: `std.Io.File.stdout().writer(io, &buf)` then `.interface` and `flush()`. All take an `Io` value - `std.Options.debug_io` works single-threaded.
- **`Reader.takeDelimiterExclusive` leaves stream state unmodified on `error.StreamTooLong`:** retrying it immediately loops forever (the oversized line is still pending). Drain the line or read bytewise instead.
- **`std.Io.Dir.cwd()` cannot iterate:** iterating the returned handle is *illegal behavior with no error* (documented in `std/Io/Dir.zig`), not a runtime failure. Open a real handle with `openDir(io, ".", .{ .iterate = true })` before mounting or listing.
- **`std.Io.Dir` shape notes:** `openDir` rejects an empty sub_path, so handle a mount point itself directly; mkdir -p is `createDirPath(io, path)`; `writeFile(io, .{ .sub_path, .data })` does not create parent directories.
- **`std.EnumSet` and `std.StaticBitSet` have no `initEmpty`:** use the decl literal `.empty` (or `.full`; `EnumSet` also has `initMany`, `initOne`).
- **Never delete files inside `.zig-cache/o/`:** the cache manifests still point at them, so cached `run test` steps then fail with no useful message. Remove the whole `.zig-cache` (it is rebuilt) or nothing.
- **`Allocator.dupeZ` is gone:** use `allocator.dupeSentinel(u8, slice, 0)`.
- **`std.fs.path` is a deprecated shim:** path helpers (`dirname`, `stem`, `basename`) live in `std.Io.Dir.path`.
- **0.17 `main` can take `std.process.Init`:** `pub fn main(init: std.process.Init) !u8` gives `init.gpa`, `init.io`, `init.arena`, and args via `init.minimal.args.toSlice(arena)`.
- **`+- run test w` plus `failed command:` is not a failure:** the 0.17 build runner prints a passing step that wrote to stderr this way (`w` = wrote output). Check the `Build Summary` line and the exit code instead.
- **Struct `@typeInfo` has no `.fields` in 0.17:** `@typeInfo(T).@"struct"` holds parallel slices `field_names`, `field_types`, `field_attrs` (plus `decl_names`); `@Struct(layout, backing, names, types, attrs)` builds one back.
- **Builtins are not function values:** `@floor` / `@ceil` cannot be passed as a `fn (f32) f32` argument (`expected parameter list`); pass a small enum and `switch` to the builtin instead.
- **A field may not share a name with a file-level declaration:** in a file-struct, `const scaling = @import(...)` plus a field `scaling: scaling.Scaling` is `duplicate struct member name`; rename the field.
- **A parameter may not shadow a declaration of its container, methods included:** `fn addFace(atlas: *GlyphAtlas, face: *FontFace)` beside `pub fn face(...)` is `function parameter shadows declaration`; rename one of them. File-level consts used only by tests count too (`const tick_seconds` under the tests clashes with a `tick_seconds` parameter). Nested structs count as well: a parameter of a function inside a nested struct clashes with a method of the file's struct (`pruneEntities(record, world: ...)` in `Host.ModuleRecord` beside `pub fn world`).
- **`@floatCast` from f64 to f32 never traps:** out-of-range values become +/-inf, so check `std.math.isFinite` after narrowing. Widening an f32 with `@floatCast` keeps its exact binary value (`6.4` shows as `6.400000095367432`); print it with `{d}` and parse as f64 to get the short decimal (see `MovementParams.widen`).
- **Untyped file-level number constants break mixed division:** `const h = 2;` then `h / @tan(x)` at comptime is "ambiguous coercion of division operands"; give such constants a type (`const h: f32 = 2;`).
- **`std.Io.net.Socket` has no non-blocking mode; a zero timeout gives one:** `receiveTimeout`/`sendTimeout` with `.{ .duration = .{ .raw = .zero, .clock = .awake } }` try the syscall once with `MSG_DONTWAIT` and return `error.Timeout` when it would block (see `net.Socket`). Plain `receive` blocks.
- **A dual-stack IPv6 socket reports IPv4 peers as IPv4-mapped addresses** (`[::ffff:127.0.0.1]`), which do not `eql` the plain `127.0.0.1`. Convert with `Ip4Address.fromIp6`; sending to a plain IPv4 address from such a socket works.
- **`@abs` of a signed integer returns the unsigned type:** `@abs(a - b)` on `i96` values is a `u96`, so adding it to an `i96` fails with "incompatible types"; `@intCast` it back.
- **`std.crypto` length constants can be narrow typed integers:** AEGIS `tag_length` is `tag_bits / 8` with `tag_bits: u9`, so `1200 - (8 + Aead.tag_length)` fails at comptime with "type 'u9' cannot represent integer value '1200'". Give constants built from them a type (`const overhead: usize = ...`).
- **`std.meta.Int` is gone:** build an integer type with the `@Int(.unsigned, bits)` builtin instead.
- **`std.ascii.indexOfIgnoreCase` is now `findIgnoreCase`:** the `indexOf*` searches in `std.ascii` were renamed to `find*` (`findIgnoreCase`, `findIgnoreCasePos`).
- **`@max` of comptime-known lengths takes the smallest fitting type:** `@max(a.len, b.len) + 2` with lengths 14 and 10 is a `u4`, so the `+ 2` overflows at comptime. Widen first: `@as(usize, @max(a.len, b.len)) + 2`.
- **Atomic file replace is `Dir.createFileAtomic` + `File.Atomic.replace`:** pass `.replace = true` at creation or `replace` hits an assertion; `.make_path = true` creates missing folders. Always `deinit` it (it deletes the temp file when the write was abandoned). Write through `file.file.writer(io, &buf)`, whose `.err` holds the real error behind `error.WriteFailed` (see `Vfs.DirSource.write`).
- **`std.Io.File.Permissions` differs per OS:** on POSIX it is a mode enum with `fromMode(0o600)`/`toMode`; on Windows it is file attributes with no mode, and on WASI `u0`. Guard with `@hasDecl(std.Io.File.Permissions, "fromMode")` (see `Vfs.DirSource.ownerOnly`). `createFileAtomic` takes it as `.permissions`, and the replaced file keeps the new mode.
- **`std.Io.Mutex` needs the `Io` and can be canceled:** `m.lock(io)` returns `error.Canceled`; use `m.lockUncancelable(io)` where there is nothing to cancel, and `m.unlock(io)`. Initialise with `.init`.
- **comptime tables:** a `const` built in a comptime block and returned as an anonymous struct literal (`break :blk .{ .vertices = vertices }`) keeps comptime fields, and taking `&table.vertices` at runtime fails with "runtime value contains reference to comptime var". Give the result a named struct type: `const final: Box = .{ ... }; break :blk final;`.
- **`std.DynamicBitSetUnmanaged` is deprecated:** it is now an alias of `std.bit_set.Dynamic` (unmanaged: `initEmpty(gpa, len)`, `deinit(gpa)`); the managed one is `std.bit_set.DynamicManaged`.
- **`std.fmt.bufPrintZ` is gone:** use `std.mem.printSentinel(buf, fmt, args, 0)` for a `[:0]u8` (`std.fmt.bufPrintSentinel` still exists but is deprecated).
- `std.BoundedArray` is gone: use a fixed array with a length, or an `std.ArrayList` with an allocator.
- **Looping over `@typeInfo(T).@"struct".field_types` needs `inline for`:** a plain `for` indexes the slice at runtime ("values of type 'type' must be comptime-known"). A helper summing field sizes must return `comptime_int` and use `comptime var` (see `packedSize` in `core/packed_sections.zig`).
- **A file-level struct's fields and top-level declarations share one namespace:** a `const tick_seconds` in the test section of a file whose struct has a `tick_seconds` field fails with "duplicate struct member name". Name test constants apart (`test_tick_seconds` in `net/LineOfSight.zig`).
- **`std.fmt.bufPrintZ` and `std.posix.getenv` are gone in 0.17:** use `std.fmt.bufPrintSentinel(buf, fmt, args, 0)` and `std.c.getenv`.
- **A function no test calls is never compiled:** `_ = &SomeFile` in a test block does not analyze its functions, so `zig build test` can pass while `zig build` fails. Use `std.testing.refAllDecls`, and always run both.
- **`zig fetch` takes a branch as `#name`, not `?ref=name`:** `git+https://host/repo?ref=agon` ignores the query and pins the default branch with no error. Fetch `git+https://host/repo#agon`; `--save` then writes `?ref=agon#<commit>`.
- `std.Io.net.IpAddress.parseLiteral` needs brackets for IPv6 even with no port (`[::1]`) and returns port 0 when none is given; `parseIp6` takes the bare form.
- **`break` or `continue` of an `inline for` under a runtime `if`** is "comptime control flow inside runtime block". Guard the body with the condition instead, or put the loop in a function and `return`.
- **Captures may not shadow a container's functions:** `|image|` in a method of a struct that has `fn image` does not compile; name such functions `readImage`.
- **`-0` as an integer literal does not compile** ("integer literal '-0' is ambiguous"), even where a float is expected; write `-0.0`.
- **A new `build.zig.zon` needs the fingerprint zig suggests:** write `.fingerprint = 0x0,` and `zig build` prints the value to use. The Windows no-console flag is `exe.subsystem = .windows` on the `Compile` step, not on the module.
- **Single instance lock is `createFile` options:** `.{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }` returns `error.WouldBlock` when another process holds it, and the OS drops the lock when the process dies. There is no append mode, so append with `file.length(io)` plus `writePositionalAll`.
- **No `std.posix.getpid`, no `SetConsoleCtrlHandler` in std:** use `std.os.linux.getpid()`, `std.os.windows.GetCurrentProcessId()`, `std.c.getpid()` (macOS), and declare `extern "kernel32" fn SetConsoleCtrlHandler(...) callconv(.winapi)` yourself. POSIX signals: `std.posix.sigaction(.TERM, &.{ .handler = .{ .handler = fn }, .mask = std.posix.sigemptyset(), .flags = 0 }, null)`.
- **`{t}` prints an error or enum tag name** in `std.fmt` (`log.warn("failed: {t}", .{e})`), no `@errorName` needed.
