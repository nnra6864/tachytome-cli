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

## 2. Requests and clients
- [x] `--exit-when-idle` and `pair` parsed, `pair` only prints "not yet" for now. Other arguments print usage and exit 2.
- [x] Reads `daemon/in/` every 250 ms in file name order, parses every request type in DESIGN, deletes each file, logs and skips bad ones. Temp names are never read.
- [x] Clients: `hello` and `clients/<pid>` files, a client is gone after 15 s.
- [x] `queue.json` kept and written atomically on change, read back on start: `submit`, `replace`, `cancel`, `move`, `hold`, `unhold`, `retry`, `queue_pause`, `queue_resume`, `claim`, `ack` change it, nothing runs yet.
- [x] Claims released when their client goes away.
- [x] URL headers live only in memory, a restart turns such jobs `failed` with `error: "headers"`.
- [x] `devices` stored in `devices.json`, every device `offline` but `local`, `idle`.
- [x] `--exit-when-idle` exits after 60 s with no client and no job, `stay` turns it off, a plain `tachytome` sends `stay` when the lock is taken.

Done when: tests cover parsing every request type and bad input, every queue change, file name order, `queue.json` round trips without headers, claim release, idle exit and `stay`.

## 3. Capabilities
- [x] ffmpeg version, `-encoders` and `-bsfs`, hardware encoders self tested, see Capabilities.
- [x] `local` uses the program from `hello`, rerun when its mtime changes.
- [x] Shown in `devices.json`.

Done when: tests cover parsing `-version`, `-encoders` and `-bsfs` output from real ffmpeg 7, 8 and 9 samples.

## 4. Local renders
- [x] Scheduling on `local` as in DESIGN, `needs` checked against its capabilities.
- [x] Runs `args` with `{input}`, `{output}`, `{headers}` filled, `-progress pipe:1`, progress to `jobs/<id>.json`, stderr tail kept for `log`.
- [x] `pause`, `resume` (signals, `NtSuspendProcess` on Windows), `cancel` kills and deletes `temp`, `replace` restarts.
- [x] Exit code 0 and `temp` exists is `done`, anything else `failed`.
- [x] Restarts as in DESIGN: a `rendering` job back to the front, its ffmpeg killed if still alive.
- [x] Stopping the daemon kills a hanging capability probe instead of waiting for its timeout.

Done when: a test renders a generated clip with real ffmpeg (skipped without ffmpeg) through submit, pause, resume and done, cancel deletes `temp`, a killed daemon's job restarts on the next start.

## 5. Wire format and handshake
- [x] Version exchange, frames, ChaCha20-Poly1305 with counter nonces.
- [x] `Noise_NNpsk0_25519_ChaChaPoly_SHA256`.
- [x] A peer closing mid write can't kill the daemon with SIGPIPE.

Done when: the handshake passes the Noise test vectors, frames round trip, a tampered or replayed frame closes the connection, a counter never repeats.

## 6. Pairing
- [x] CPace over Ristretto255 with MAC confirm.
- [x] The pairing exchange from DESIGN's Pairing, keys stored in `daemon/keys/`, `pairing.json`.
- [x] The listener on `TACHYTOME_PORT` or `23800`.
- [x] `pair_code`, `pair` and `unpair` requests.
- [x] `tachytome pair` prints the code and waits, for testing and headless devices. Tachytome's device list shows it too, built in Tachytome.

Done when: CPace passes the draft's Ristretto255 vectors, two daemons pair over loopback, a wrong code closes the window, keys survive a restart.

## 7. Device status
- [x] The host dials every device that's on, pings, redials with backoff, fills `devices.json`.
- [x] `unpair` also tells the device when it is reachable.

Done when: a loopback test sees a device go `idle`, `offline` after it's killed, `idle` again after a restart.

## 8. Jobs on devices
- [x] Scheduling across devices, busy ones skipped.
- [x] Upload with resume and BLAKE3, run with placeholders, progress, cancel, pause.
- [x] Download with resume and hash into `temp`, `done`, `ack`, 7 day cleanup.
- [x] Back to `waiting` after `grace`, the old copy cancelled on reconnect.

Done when: a loopback test renders a generated clip through two daemons, survives a dropped connection mid upload, mid render and mid download, and a requeued job's old copy is cancelled on reconnect.

## 9. Releases
- [x] A Forgejo workflow on git.nnstdios.com builds every target in DESIGN's Platforms on a tag push and attaches them to the release, like Tachytome's `.forgejo/workflows/`.

## Later, not urgent
- [x] `rename` request: a device's key and entry take a new name, e.g. two Termux phones both called `localhost`.
- [x] Pairing a name that already has a key never overwrites it: the host keeps the new key in memory, `pairing.json` says so, and Tachytome asks to overwrite, rename or cancel.
- [x] Every install has a random id its peers learn when pairing: pairing again asks nothing and keeps the name, and two hosts with the same hostname don't replace each other's key on a device.
- [x] Several addresses per device, e.g. its LAN and its NetBird one: the host tries them in order and uses the first that answers with the device's key, `devices` and `devices.json` carry the list, and a job goes on when the address changes.
- [x] Pairing by request, see DESIGN. The port is open whenever remote is on. The screens are Tachytome's TODO.
- [x] `remote`: a switch, off by default, without which nothing listens or is dialed, from Tachytome or `tachytome remote on|off`.
- [x] Pausing one machine: `tachytome pause`, `pause-when-done`, `resume` and `p` in the terminal, a host's render goes back to it.
- [x] Farms: `tachytome farm on|off` hands the jobs of hosts on, several jobs per connection, `add`, `remove` and `devices` for machines without mpv.

- [x] Pausing the queue from a terminal, `P` or `tachytome pause-queue`.
- [x] Options for machines without mpv, `tachytome set`: whether a farm renders too, what a restart does with the jobs of hosts.
- [x] Farms behind farms, and hosts that are devices of their own farm.
- [x] Machines of different versions work together, what is too far apart says which side to update.
- [x] Containers for a device and a farm, with a compose file for Podman and Docker and a script to attach.
- [x] `tachytome add` numbers a device whose name is taken, or calls it what you say.
- [x] Pairing in the attached terminal, `c` for a code, `a` to add a device, `y` and `n` for a request, and the time a code has left counts down.
- [x] Containers use the machine's network and name servers, so names of a VPN work.

- [x] A panel in the terminal instead of only the log: devices, renders, settings and keys for all of it.

## What devices can do
Tachytome only offers what the devices that are on can render, and says which device a render waits for.
- [x] What a device can do is kept over a restart of the daemon, from the last `devices.json`.
- [x] `drop`, the feature cut-outs need, so they only go to devices with FFmpeg 5.0 or newer.

## The engine
The daemon does everything a render needs, so any player can use it, e.g. VLC: it sends a file, the marks and the options and has its own UI.
Marks stay in the player, it knows the current time. Tachytome in mpv works fully without the daemon and always comes with all it needs.
In this order, each is its own step. `doc/DESIGN.md` changes with each, Tachytome's `TODO.md` has the Lua side.
- [x] Finishing renders: moving the output, trashing the source, counting the stats.
- [x] A small Lua inside the daemon runs Tachytome's own files, so nothing is written twice. A test builds the same ffmpeg command in both.
- [x] A request with a file, marks and options, the daemon makes the job. Options, presets and effects come from Tachytome's configs.
- [x] Cutting what's sent to devices, with no player open.
- [x] Cut-outs and joining.
- [x] Downloads.
- [ ] The text a UI needs: names, descriptions and values of options, estimates, why something can't be rendered.
- [ ] `tachytome render` and a page in the wiki on making your own UI.

## Status in a terminal
- [ ] `tachytome status` or something like that shows the progress of renders etc., without opening the panel.

## Farms for others
In this order, each is its own step. `doc/DESIGN.md` and Tachytome change with the first one.
- [ ] Invites: `tachytome invite` on a farm prints one line with its address and a long key, pasted in Tachytome's Devices instead of an address. It pairs without anybody answering on the farm, works once, and is one machine at a time. It can have a name and an end date, for itself and for the access it gives.
- [ ] The panel lists the paired hosts too and can remove one, now it only shows their renders.
- [ ] The owner's side as commands with `--json`: list hosts and invites, see what each renders, remove one. All a panel or a payment service needs, those are their own projects and only call these.
- [ ] Tachytome says when access ended, and that the owner of a farm can see the clips.
- [ ] Before strangers get one: every render in a sandbox, without the machine's files and its network, also for URLs. `src/portable.zig` only catches mistakes.
- [ ] Limits per host: renders at once, size, time and disk, and hosts take turns so none has the farm for itself.

## When all is done
- [ ] A ready made container image, so nobody has to build it: the release workflow builds it for x86_64 and aarch64 and puts it in a registry, GitHub's or the forge's own, and `compose.yaml` pulls it. Building it yourself stays possible.

## Loose ends
- [ ] Check on real Windows that `tachytome pair` and the usage text print in cmd.exe and PowerShell, wine can't show it.
- [ ] A pairing `last` from the same unix second as the daemon's start counts as fresh.
- [ ] Two `zig build test` runs failed so far, the last test running was the log rotation test. Dozens of others passed, find it if it fails again.
