# TODO

Steps in order, one at a time. `[?]` marks a question for the human before that step starts.
Each builds a part of `doc/DESIGN.md`.

## 1. Daemon skeleton
- [x] `build.zig` with the `tachytome` executable, a `test` step, Windows subsystem on Windows targets.
- [x] No arguments starts the daemon, any argument prints usage and exits 2.
- [x] Finds Tachytome's state dir like `platform.get_state_dir()` does, creates `daemon/`.
- [x] Holds `daemon/lock`, a second daemon logs that one is running and exits 0.
- [x] Writes `daemon/daemon.json` and rewrites `beat` every 2 s.
- [x] Logs to stderr and to `daemon/daemon.log`, capped.
- [x] Exits cleanly on SIGINT/SIGTERM, Ctrl+C on Windows.

Done when: `zig build test` passes, a second instance exits, `beat` moves, and it builds for
`x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-windows`, `aarch64-macos`.

## 2. Requests
- [ ] Reads `daemon/in/` every 250 ms, parses each request, deletes it, logs and skips bad ones.
- [ ] `devices` is stored in `daemon/devices.json` with every device `offline` for now.

Done when: tests cover parsing every request type, a half written temp file is never read, bad JSON is skipped.

## 3. Capabilities
- [ ] ffmpeg version and encoder list, hardware encoders self tested, see Capabilities.
- [ ] Rerun when the ffmpeg binary's mtime changes.

Done when: tests cover parsing `-version` and `-encoders` output from real ffmpeg 7, 8 and 9 samples.

## 4. Wire format and handshake
- [ ] Version exchange, frames, ChaCha20-Poly1305 with counter nonces.
- [ ] `Noise_NNpsk0_25519_ChaChaPoly_SHA256`.
- [ ] A peer closing mid write can't kill the daemon with SIGPIPE.

Done when: the handshake passes the Noise test vectors, frames round trip, a tampered or replayed frame closes the connection, a counter never repeats.

## 5. Pairing
- [ ] CPace over Ristretto255, MAC confirm, PSK exchange, keys stored in `daemon/keys/`.
- [ ] `pair_code` and `pair` requests, `unpair`.
- [ ] `tachytome pair` prints the code and waits, for testing and headless devices. Tachytome's device list shows it too, built in Tachytome.

Done when: CPace passes the draft's Ristretto255 vectors, two daemons pair over loopback, a wrong code closes the window, keys survive a restart.

## 6. Device status
- [ ] The host dials every device that's on, pings, redials with backoff, fills `devices.json`.

Done when: a loopback test sees a device go `idle`, `offline` after it's killed, `idle` again after a restart.

## 7. Jobs
- [ ] Submit, busy, upload with resume and BLAKE3, ffmpeg run with placeholders, progress, cancel, pause.
- [ ] Download with resume and hash, `done`, `ack`, 7 day cleanup.
- [ ] `lost` after `grace`, cancel on reconnect.

Done when: a loopback test renders a generated clip through two daemons, survives a dropped connection mid upload, mid render and mid download, and a `lost` job is cancelled on reconnect.

## 8. Releases
- [ ] A Forgejo workflow on git.nnstdios.com builds every target in DESIGN's Platforms on a tag push and attaches them to the release, like Tachytome's `.forgejo/workflows/`.
