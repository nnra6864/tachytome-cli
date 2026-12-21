# Design

`tachytome` is a daemon that renders Tachytome's cuts on other devices.
The same binary runs on every machine: on the host it sends jobs and fetches results, on a device it renders them.
Running it with no arguments starts the daemon.

Local renders do not use it. Tachytome still spawns ffmpeg itself for the `local` device, so the daemon only matters once other devices are in the list.

## Words

| Word   | Means                                                                         |
|--------|-------------------------------------------------------------------------------|
| host   | The machine whose Tachytome queued the job. Owns the device list.             |
| device | A paired machine that renders jobs for the host. Any machine can be both.     |
| job    | One render: an input, an ffmpeg command, an output. Has a UUID from the host. |
| peer   | The daemon on the other end of a connection.                                  |

## Pieces

```
mpv + Tachytome (Lua)  --files-->  host daemon  ==TCP, encrypted==>  device daemon  -->  ffmpeg
                       <--files--               <==================                 <--
```

- Lua cannot open sockets, so Lua and the local daemon talk through files (below). No process is spawned per check.
- Daemons talk over one TCP connection per pair, encrypted and authenticated with keys from pairing.
- Discovery is not planned: the user enters an address. Default port `47231`, `host:port` overrides it.

## Files (Lua <-> local daemon)

Everything is under Tachytome's state dir (`platform.get_state_dir()` in Tachytome) in `daemon/`:

| OS      | State dir                                                    |
|---------|--------------------------------------------------------------|
| Linux   | `$XDG_STATE_HOME/tachytome`, else `~/.local/state/tachytome` |
| macOS   | `~/Library/Application Support/tachytome`                    |
| Windows | `%LOCALAPPDATA%\tachytome`                                   |

| Path                    | Writer | What                                                                        |
|-------------------------|--------|-----------------------------------------------------------------------------|
| `daemon/lock`           | daemon | Held while a daemon runs, a second one exits.                               |
| `daemon/daemon.json`    | daemon | `version`, `pid`, `port`, `beat` (unix seconds, rewritten every 2 s).       |
| `daemon/devices.json`   | daemon | One entry per device in the list, see below, rewritten on change.           |
| `daemon/in/*.json`      | Lua    | Requests, one per file, written to a temp name and renamed. Daemon deletes. |
| `daemon/jobs/<id>.json` | daemon | A job's status, rewritten on change.                                        |
| `daemon/keys/`          | daemon | Own identity key and pinned peer keys. Never in Tachytome's config.         |
| `daemon/work/<id>/`     | daemon | On a device: the job's input and output.                                    |

Every file written for the other side is written to a temp name in the same folder and renamed, so a reader never sees half a file.
The daemon reads `in/` every 250 ms. Lua reads status files on its existing 0.5 s timer.
A daemon whose `beat` is older than 10 s counts as not running.

### Requests

| `type`            | Fields                                               | Does                                                      |
|-------------------|------------------------------------------------------|-----------------------------------------------------------|
| `devices`         | `list: [{name, address, on}]`, `grace`               | The device list from Tachytome's config, in order.        |
| `pair`            | `address`, `code`                                    | Pairs with the device at `address`.                       |
| `pair_code`       |                                                      | Opens pairing on this machine for 2 minutes, see Pairing. |
| `unpair`          | `name`                                               | Forgets the device's key on both ends if reachable.       |
| `submit`          | `id`, `device`, `input`, `args`, `output`, `encoder` | Sends a job, see Jobs.                                    |
| `cancel`          | `id`                                                 | Stops the job wherever it is and deletes its files there. |
| `pause`, `resume` | `id`                                                 | Pauses or resumes ffmpeg on the device.                   |
| `ack`             | `id`                                                 | Tachytome took the result, the job's files can go.        |

### devices.json entry

`name`, `address`, `paired`, `state` (`offline`, `idle`, `busy`, `unpaired`), `job` (id or null), `ffmpeg` (version string), `encoders` (names that passed the self test), `rtt_ms`, `last_seen` (unix seconds).

### jobs/<id>.json

`state`: `uploading`, `rendering`, `downloading`, `done`, `failed`, `lost`.
Also `device`, `bytes`/`total` while moving files, `progress` (the last block of ffmpeg's `-progress` output, as text, so Tachytome's `read_progress` reads it unchanged), `error`, `log` (the tail of ffmpeg's stderr on failure), `hash` once done.

## Capabilities

At start, and when the ffmpeg binary's mtime changes, the daemon runs `ffmpeg -hide_banner -version` and `-encoders`.
Hardware encoders (`*_nvenc`, `*_qsv`, `*_vaapi`, `*_amf`, `*_videotoolbox`, `*_mediacodec`) are listed even without the hardware, so each one is tested with a one frame encode of `-f lavfi -i color=s=256x256` to `-f null -`, and only those that pass are reported.
A device reports these to its host on connect and when they change.

## Wire format

- TCP, Nagle off. One connection per host and device pair, the host dials.
- Before encryption: the dialer sends `tachytome` + protocol version `u16` LE. The listener answers with its own version. Different major, both close.
- Then the handshake, then frames: `u32` LE length, then ChaCha20-Poly1305 ciphertext with a 64-bit counter nonce per direction. A frame that fails to decrypt closes the connection.
- Plaintext: `u8` message type, then the body. Control messages are JSON, file chunks are raw bytes after a small fixed header (job id, offset).
- Every format carries a version from its first commit.

### Handshake

`Noise_NNpsk0_25519_ChaChaPoly_SHA256`, with the 32 byte key from pairing as the PSK and the peer names in the prologue.
Mutual auth by knowing the PSK, forward secrecy from the fresh X25519 keys. Checked against the Noise test vectors.

### Pairing

1. The device opens pairing (Tachytome's device list, or `tachytome pair`), its daemon shows a 6 digit code, valid for 2 minutes.
2. On the host the user enters the device's address and the code.
3. The daemons run CPace over Ristretto255 (`std.crypto.ecc.Ristretto255.fromUniform` as the map), with the code as the password, then confirm with a MAC both ways.
4. Under the CPace key they exchange names and a fresh 32 byte PSK, each side stores it in `daemon/keys/`.

A wrong code closes the pairing window, so a code can be guessed once, not a million times. Checked against the CPace draft's Ristretto255 test vectors.

### Liveness

Either side sends a ping after 5 s without traffic. 15 s without any frame counts as dropped and the host redials with backoff (1, 2, 4, then every 5 s).
A device keeps rendering while dropped. After `grace` seconds (Tachytome option, 60 by default) the host marks its job `lost` and Tachytome requeues it.
On reconnect the device lists its jobs, and the host cancels any the host marked `lost`, so a job never finishes twice.

## Jobs

1. Tachytome extracts the cut with stream copy, keeping timestamps, so `args` work on it unchanged. A URL input is sent as the URL and its headers instead, and the device fetches it itself. Headers are never written to disk on either end.
2. `submit` names the device. A device renders one job at a time and answers `busy` if it has one, Tachytome then tries the next device.
3. Upload in 1 MiB chunks. On reconnect the device says how many bytes it has and the host resumes there. The device checks the BLAKE3 hash of the whole file before starting.
4. `args` use the placeholders `{input}` and `{output}`, the device fills in paths inside `work/<id>/`. Arguments with other absolute paths, `..` or a URL other than the input are refused. Pairing a device trusts it to run ffmpeg as its user, nothing more.
5. ffmpeg runs with `-progress pipe:1`, the device forwards each block.
6. When done the device sends the output's size and BLAKE3 hash, and the host downloads it, resuming on reconnect, into a temp file next to `output`, checks the hash, then renames it.
7. `done` in the job file, Tachytome trashes the source and records stats only after that, then sends `ack`. The device deletes the job's files on `ack`, or after 7 days.

If every mpv is closed, the host daemon still finishes downloads. Tachytome picks up `done` jobs when it starts next.

## Platforms

| Target                                 | Notes                                 |
|----------------------------------------|---------------------------------------|
| x86_64 and aarch64 Linux, musl, static | Also runs in Termux on Android.       |
| x86_64 and aarch64 Windows             | Windows subsystem, no console window. |
| x86_64 and aarch64 macOS               |                                       |

Pause uses `SIGSTOP`/`SIGCONT` where there are signals, Windows has no pause for now, like local renders.
