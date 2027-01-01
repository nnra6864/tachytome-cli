# AGENTS.md

Rules for any coding agent working on tachytome-cli. Read all of it before you start.

## What this is

`tachytome`, a daemon in Zig 0.17.1 that renders Tachytome's cuts on other devices.
Tachytome itself is the mpv script at `~/.config/mpv/scripts/tachytome`, its `AGENTS.md` covers the Lua side.
Read `doc/DESIGN.md` before touching anything, it is the contract with Tachytome. A change to it is a change to both repos, ask first.

## Hard rules

1. **Never push**, never branch, rebase or amend. Commit each verified step on `master`.
2. **One step at a time.** Do exactly one step from `TODO.md`, make its "Done when" pass, tick it, commit, then stop and report.
3. **Don't trust your memory of Zig.** Std changes between versions. Look up every API you are not sure of in the std source (`zig env`, `.std_dir`) or `doc/generated/zig/` (`./fetch-docs.sh` makes it). Read `doc/ZIG_NOTES.md` first, add a line when you hit a gotcha.
4. **No dependencies** without asking. Lua 5.2 in `vendor/lua` is the only one. Std has what this needs: `std.Io.net`, `std.process`, `std.crypto` (X25519, Ristretto255, ChaCha20-Poly1305, BLAKE3, HKDF), `std.json`.
5. **Don't invent features.** Build what the step says. Ideas go under "Notes" in your report.
6. **Ask about design, verify the rest yourself.** Compile errors, tests and APIs you check, protocol or UX choices you ask about.
7. **Plain ASCII** in code, docs and commits, except the README's dedication. Check with `git diff --cached | grep -P '[^\x00-\x7F]'`.
8. **Never write secrets in logs**, and never write request headers to disk.

## Reading large files

Never open a whole std file or a doc over about 300 lines. Search with line numbers, then read 40 to 120 lines around the hit.

```sh
rg -n "pub fn listen" "$(zig env | sed -n 's/.*\.std_dir = "\(.*\)".*/\1/p')/Io/net.zig"
rg -n "pattern" doc/generated/zig/
```

## Priorities

1. Readable and maintainable, the human reviews and maintains all of it.
2. Light on the host: no busy loops, no polling faster than the design says, nothing that costs a game a frame.
3. Cleverness last.

## Code style

- Idiomatic Zig, `zig fmt` on everything.
- Types `PascalCase`, functions `camelCase`, variables, fields and constants `snake_case`.
- A struct gets its own `PascalCase.zig` file (`const Foo = @This();`), function collections are `snake_case.zig`.
- Error sets and `try`, no silent catches. `catch unreachable` only for real invariants, with a comment.
- Allocators passed explicitly, `init`/`deinit` on anything that allocates. No globals except the logger.
- `///` doc comments on public declarations, one to three lines on what a caller can't see from the signature. Inline `//` comments rarely, only for why: edge cases, workarounds, surprising order.
- Name magic numbers. Timeouts and sizes from `doc/DESIGN.md` are named constants in one place.

## Testing

`zig build test`. Tests at the bottom of the file they test, named for the behavior.
Test what a careful senior developer would be nervous about: parsing, framing, the handshake and pairing against published test vectors, nonce counters, resume offsets, state machines, timeouts.
Network code is tested over loopback or an in-memory transport, never a real LAN.
Skip tests for trivial code.

## Tachytome's Lua

`lua/tachytome/` and `lua/files.zig` are made by `./sync-lua.sh [<tachytome>]`, never edit them, change Tachytome and run it again.
`lua/host.lua` and `lua/json.lua` are ours. Tachytome's files run on LuaJIT in mpv and on Lua 5.2 here, so only what both have.

## Commits

`<type>: <what the user gets, in one plain sentence>`, types `feat`, `fix`, `docs`, `test`, `refactor`, `style`, lowercase after the colon:

```
feat: the daemon exits when another one is already running
```

End with the co-author line your tool requires, if any.

## Workflow for each step

1. Read the step in `TODO.md` and the part of `doc/DESIGN.md` it builds.
2. Look up the APIs you need.
3. Build that step only.
4. `./sync-lua.sh --check`, `zig fmt`, `zig build test`, and `zig build -Dtarget=x86_64-windows` plus `-Dtarget=aarch64-linux-musl` still compile.
5. Tick the step, commit.
6. Report: what changed, how you verified it, gotchas added to `doc/ZIG_NOTES.md`, notes for the human.

## Environment

- The working directory is the repo root.
- Temporary files go in your scratch dir. Tests that touch the filesystem use `std.testing.tmpDir`.
- Use a scratch state dir when running the daemon by hand (`XDG_STATE_HOME=<scratch>`), never the real one.
