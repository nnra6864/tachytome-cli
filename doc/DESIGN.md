# Design

`tachytome` is a daemon that runs Tachytome's renders.
It owns one queue for every mpv on the machine, keeps rendering when mpv closes or crashes, and can send jobs to other devices.
The same binary runs on every machine: on the host it queues and sends jobs, on a device it renders them.

Tachytome works without it and keeps its own renderer, the daemon is a layer on top.
Tachytome in mpv builds its own ffmpeg commands, the daemon only runs them.
It finishes the renders too, so they're done also when no player is open.

It becomes an engine any player can use, step by step, see `TODO.md`: a player only sends the file, the marks and the options, the daemon makes the render out of them, see Making.
Marks and everything else about playing stay in the player. Tachytome in mpv keeps all it has and needs no daemon.

## Words

| Word   | Means                                                                           |
|--------|---------------------------------------------------------------------------------|
| host   | The machine whose Tachytome queued the job.                                     |
| client | One player running Tachytome on the host, known by its number, see Requests.    |
| device | A machine that renders jobs: `local`, or a paired one. Any machine can be both. |
| job    | One render: an input, an ffmpeg command, a temp output. Has a UUID from Lua.    |
| peer   | The daemon on the other end of a connection.                                    |
| farm   | A device that hands its hosts' jobs on to its own devices.                      |

## Pieces

```
mpv + Tachytome (Lua)  --files-->  host daemon  --> ffmpeg (local)
                       <--files--       ||
                                        ++==TCP, encrypted==>  device daemon  -->  ffmpeg
```

- Lua cannot open sockets, so Lua and the local daemon talk through files (below). No process is spawned per check.
- Daemons talk over one TCP connection per pair, encrypted and authenticated with keys from pairing.
- Discovery is not planned: the user enters an address. Default port `23800`, `host:port` overrides it.
  23800-23999 is unassigned at IANA and below every ephemeral range, the tests use 23997-23999.

## Running

| Command                                   | Does                                                                                                                                                                                      |
|-------------------------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `tachytome`                               | In a terminal attaches, see Attaching. Else runs the daemon until stopped.                                                                                                                |
| `tachytome --exit-when-idle`              | Same, but exits after 60 s with no live client and no job left. What Tachytome starts.                                                                                                    |
| `tachytome render <file> ...`             | Sends a `make` and prints its answer, see Making. Exits once it's queued, 1 if it can't be.                                                                                               |
| `tachytome pair`                          | Shows this machine's pairing code until paired or 2 minutes pass, see Pairing.                                                                                                            |
| `tachytome remote on\|off`                | Turns remote on or off, see Remote. For machines without mpv open.                                                                                                                        |
| `tachytome farm on\|off`                  | Hands the renders of hosts on to this machine's devices, see Farms.                                                                                                                       |
| `tachytome add <address> <code> [<name>]` | Pairs with a device and adds it to the list, `code` is what `tachytome pair` shows there. For machines without mpv. One whose name is taken gets a number behind it, or the `name` given. |
| `tachytome remove <device>`, `devices`    | Unpairs a device and takes it off the list, shows the list with its states.                                                                                                               |
| `tachytome pause`                         | Stops rendering on this machine, `pause-when-done` after the render it has, `resume` goes on, see Pausing.                                                                                |
| `tachytome pause-queue`                   | Starts no new render on any device until `resume-queue`, running ones finish, see Pausing.                                                                                                |
| `tachytome set [<option> <value>]`        | Shows this machine's options or changes one, see Options.                                                                                                                                 |
| `tachytome update [address]`              | Replaces it with the newest release, see Updating.                                                                                                                                        |
| `tachytome version`                       | Prints its version, `--version` too.                                                                                                                                                      |

Tachytome starts `tachytome --exit-when-idle` in the background when no daemon runs.
A plain `tachytome` started while an idle-exit one runs sends it `stay`, so it stops exiting when idle, and exits unless it's in a terminal.
Any other argument prints usage and exits 2.

### Attaching

`tachytome` in a terminal starts a daemon in the background if none runs, sends `stay` and `list`, and shows a panel over the whole terminal: the devices, the renders of this machine and of others, the settings, and the end of `daemon.log`.
It is a client like Tachytome, it only reads the files below and sends requests. A line above the keys has questions, news and what Enter does.

| Key                      | Does                                                                                                                                            |
|--------------------------|-------------------------------------------------------------------------------------------------------------------------------------------------|
| `j`, `k`, arrows         | Pick a row.                                                                                                                                     |
| Enter, Tab               | On a device turns it on or off, on a setting changes it, on a render pauses or resumes it, or tries a failed one again.                         |
| `d`                      | Removes and unpairs a device, or cancels a render. Asks first.                                                                                  |
| `a`                      | Asks for the address and the code of a device and adds it, like `tachytome add`. Esc or Ctrl+C there cancels.                                   |
| `c`                      | Opens pairing like `tachytome pair`. The code and its time are shown while it's open, whoever opened it.                                        |
| `y`, `n`                 | Accept or refuse a machine that wants to pair, which is asked about whenever one does. The log line of a request says to run `tachytome`.       |
| `p`                      | Pauses this machine or resumes it, see Pausing. While it renders for a host, asks: `c` gives that render back, `w` waits for it, Esc leaves it. |
| `P`                      | Pauses the queue or resumes it, like `pause-queue`.                                                                                             |
| `l`                      | Shows only the log, and back.                                                                                                                   |
| `q`, the terminal closes | Leaves, the daemon keeps running, also one that would have exited when idle.                                                                    |
| Ctrl+C                   | Sends `stop`. While this machine renders, only when pressed again within 10 s. After that, leaves.                                              |

- Renders of other machines are only shown, their own machine pauses and cancels them.
- Autostart, a job in a shell's background and redirected output are no terminal, the daemon runs right there.
- If none can be started in the background it runs right there too, which prints why.
- It ends when the daemon does, by itself or because something else stopped it.
- A daemon that still runs 10 s after `stop` hangs or is older than 0.0.4, which refuses `stop`. It gives up then and prints the command that kills it.
- The Windows build isn't a console program, so a shell doesn't wait for it and keeps the keyboard. There it opens a window of its own, if a shell started it.

## Files (Lua <-> local daemon)

Everything is under Tachytome's state dir (`platform.get_state_dir()` in Tachytome) in `daemon/`:

| OS      | State dir                                                    |
|---------|--------------------------------------------------------------|
| Linux   | `$XDG_STATE_HOME/tachytome`, else `~/.local/state/tachytome` |
| macOS   | `~/Library/Application Support/tachytome`                    |
| Windows | `%LOCALAPPDATA%\tachytome`                                   |

| Path                    | Writer | What                                                                                                                  |
|-------------------------|--------|-----------------------------------------------------------------------------------------------------------------------|
| `device_list.json`      | Lua    | In the state dir itself: `version`, `list` as in the `devices` request. `tachytome add` and `remove` write it too.    |
| `daemon/lock`           | daemon | Held while a daemon runs, a second one exits.                                                                         |
| `daemon/daemon.json`    | daemon | `version`, `pid`, `port`, `beat` (unix seconds, every 2 s), `rendering`, `guest`, `pause`, `queue_paused`, `release`. |
| `daemon/clients/<n>`    | Lua    | Rewritten every 5 s while that mpv runs, deleted on quit, see Clients.                                                |
| `stats.json`            | both   | In the state dir itself: Tachytome's totals, see Finishing.                                                           |
| `daemon/trash.json`     | daemon | The sources that wait to be trashed, and the last ones that were, see Finishing.                                      |
| `daemon/in/*.json`      | Lua    | Requests, one per file, written to a temp name and renamed. Daemon deletes.                                           |
| `daemon/queue.json`     | daemon | Every job in order with its state, rewritten on change. Survives restarts.                                            |
| `daemon/jobs/<id>.json` | daemon | A running job's live status, rewritten on change.                                                                     |
| `daemon/making/*.json`  | daemon | `make` requests whose job isn't in the queue yet, see Making.                                                         |
| `daemon/joins/`         | daemon | Files it joined, and a `.json` with what each was made from, see Joining.                                             |
| `daemon/downloads/`     | daemon | The parts of pages it downloaded, with a `.json` each, see Downloading.                                               |
| `daemon/answers/*.json` | daemon | What became of them, deleted after 10 minutes.                                                                        |
| `daemon/devices.json`   | daemon | One entry per device in the list, `local` included, rewritten on change.                                              |
| `daemon/guests.json`    | daemon | The renders hosts gave this machine, for the panel, see guests.json.                                                  |
| `daemon/id.json`        | daemon | This install's random id, see Ids.                                                                                    |
| `daemon/remote.json`    | daemon | `version`, `on`, see Remote. Missing is off.                                                                          |
| `daemon/farm.json`      | daemon | `version`, `on`, see Farms. Missing is off.                                                                           |
| `daemon/pause.json`     | daemon | `version`, `on`, see Pausing. Missing is off.                                                                         |
| `daemon/options.json`   | both   | What `tachytome set` changes, see Options.                                                                            |
| `daemon/source.json`    | both   | `version`, `url`, where the daemon was downloaded from, see Updating.                                                 |
| `daemon/keys/`          | daemon | One PSK per paired peer, see Keys. Never in Tachytome's config.                                                       |
| `daemon/pairing.json`   | daemon | The open pairing window and the latest attempt, see pairing.json.                                                     |
| `daemon/work/<id>/`     | daemon | On a device: the job's input and output, and `job.json`, what is known.                                               |
| `daemon/daemon.log`     | daemon | Log, rotated to `daemon.log.1` past 1 MiB.                                                                            |

`daemon/` is `0700`, the daemon sets that on every start, whoever made the folder. On Windows it has the permissions of `%LOCALAPPDATA%`.
Every file written for the other side is written to a temp name in the same folder and renamed, so a reader never sees half a file.
The daemon reads `in/` every 250 ms and handles requests in file name order, Lua names them `<unix ms>-<client>-<n>.json`.
It saves `queue.json` before it deletes them, so a crash loses no render.
Lua reads `queue.json` and status files on its existing 0.5 s timer, only when their mtime changed.
`rendering` is whether this machine renders, for itself or for a host, `guest` whether it's for a host. `pause` is `off`, `when_done` or `on`, `queue_paused` whether the queue is.
A daemon whose `beat` is older than 10 s counts as not running, a client whose file is older than 15 s as gone.

### Clients

`{"uses": [...]}` in `clients/<n>` is what that player needs, each in the spelling of `reads`: the file it plays, and the files that renders of its own read. None of them is trashed.
With any other content, e.g. that of an older Tachytome, nothing is trashed while it runs.

### Requests

Every request has `type`, `version` (1) and `client`. Lua creates `clients/<client>` before its `hello`.
`client` is a number below 2^32 of its own for every player, also for two in one process: `pid * 1000` plus a number below 1000. Where this file says pid of a client, it's that.
`at` is 0-based, 0 the front, past the end clamps to the end. `submit` refuses an id already queued, `move` moves only `waiting` jobs, `replace` keeps `held`, `retry` refuses a job that failed with `headers`.

| `type`                        | Fields                                                  | Does                                                                             |
|-------------------------------|---------------------------------------------------------|----------------------------------------------------------------------------------|
| `hello`                       | `ffmpeg`                                                | A client started, `ffmpeg` is the program it builds commands for.                |
| `submit`                      | a Job, `at` (index, end if missing)                     | Queues a job.                                                                    |
| `make`                        | `id`, `at`, `file`, ..., see Making                     | Makes a job out of a file, marks and options and queues it.                      |
| `describe`                    | `id`, see Describing                                    | Answers with the options and presets there are.                                  |
| `join`                        | `id`, `files`, `auto`, see Joining                      | Joins files into one.                                                            |
| `replace`                     | a Job                                                   | Swaps a job for an edited one with the same `id`, restarting it if it runs.      |
| `settings`                    | `id`, `settings`, `writes`, `finish`                    | Swaps only `settings`, and the other two if given, a running job keeps going.    |
| `keep`                        | `path`                                                  | That source isn't trashed after all, see Finishing.                              |
| `cancel`                      | `id`                                                    | Stops the job wherever it is, deletes its temp output, drops it.                 |
| `move`                        | `id`, `at`                                              | Moves a waiting job.                                                             |
| `hold`, `unhold`              | `id`                                                    | Never started while held, until `unhold` or its client goes away.                |
| `pause`, `resume`             | `id`                                                    | Pauses or resumes a running job's ffmpeg.                                        |
| `queue_pause`, `queue_resume` |                                                         | Stops or starts handing out new jobs, running ones go on.                        |
| `machine_pause`               | `when_done`                                             | Pauses this machine, see Pausing.                                                |
| `machine_resume`              |                                                         | Resumes it.                                                                      |
| `retry`                       | `id`                                                    | A `failed` job goes back to the end of the queue, one with `move` is only moved. |
| `claim`                       | `id`                                                    | This client finishes a `done` job without `finish`, see Finishing.               |
| `ack`                         | `id`                                                    | The client finished the job or showed a finished one, it's dropped.              |
| `devices`                     | `list: [{name, addresses, on}]`, `grace`, `unreachable` | Tachytome's device list, in order, `local` included.                             |
| `pair`                        | `address`, `code`                                       | Pairs with the device at `address`.                                              |
| `pair_code`                   |                                                         | Opens pairing on this machine for 2 minutes, see Pairing.                        |
| `ask`                         | `address`                                               | Asks the device at `address` to pair, see Pairing by request.                    |
| `ask_answer`                  | `id`, `yes`                                             | The user's answer to the request `id`.                                           |
| `pair_keep`                   | `to`                                                    | Stores the key of a device whose name was taken, see pairing.json.               |
| `pair_drop`                   |                                                         | Gives that key up, the device is told to forget it.                              |
| `unpair`                      | `name`                                                  | Forgets the device's key on both ends if reachable.                              |
| `rename`                      | `name`, `to`                                            | Calls a device, or a host paired with this one, `to`, see Keys.                  |
| `remote`                      | `on`                                                    | Turns remote on or off, see Remote.                                              |
| `farm`                        | `on`                                                    | Turns the farm on or off, see Farms.                                             |
| `list`                        |                                                         | `device_list.json` changed, read it. Clients send `devices` instead.             |
| `options`                     |                                                         | `options.json` changed, read it.                                                 |
| `stay`                        |                                                         | Stop exiting when idle.                                                          |
| `stop`                        | `pid`                                                   | Stops the daemon with that `pid`, another one ignores it.                        |

### Job

| Field      | What                                                                                                                                                       |
|------------|------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `id`       | UUID.                                                                                                                                                      |
| `owner`    | Pid of the client that queued it.                                                                                                                          |
| `args`     | The ffmpeg command, `args[1]` the program, `{input}`, `{output}` and `{headers}` where those go.                                                           |
| `input`    | `{path}`, or `{url, headers}`, headers as `"Name: value"` strings, joined with CRLF into `{headers}`. They stay in memory, never in `queue.json` or a log. |
| `temp`     | Host path the output is written to, next to the final one, so finishing only renames it.                                                                   |
| `needs`    | `{encoder, features}`: the ffmpeg encoder and features (`setts`, `drop`) `args` rely on.                                                                   |
| `device`   | Pinned device name, or missing for any.                                                                                                                    |
| `cut_ext`  | The extension of a smaller input with just the cut, `settings` has what making it needs, see Cutting. Missing when there is none.                          |
| `settings` | Tachytome's own data for the job, opaque to the daemon, kept and returned as is.                                                                           |
| `reads`    | Its source, missing for a URL. Only compared byte by byte, so Tachytome sends one spelling per file.                                                       |
| `writes`   | The final output, same spelling, see Shared files.                                                                                                         |
| `finish`   | What the daemon does once it's `done`, see Finishing. Missing leaves that to a client.                                                                     |

A job with URL headers can't survive a daemon restart, it comes back `failed` with `error: "headers"`, Tachytome queues it again.

### queue.json

`version`, `paused`, `jobs`: each a Job without headers plus `state`, `held`, `held_by` (pid of the client that holds it or null), `claimed` (pid or null, who finishes it), `running_on` (device name or null, a job another device rendered keeps it once `done`), `pid` (its ffmpeg while it runs locally), `error`, `had_headers`, `cut`: `{path, ready}` once a client makes one, and `finished`: `{output_size, render_s}` once the daemon finished it.
A `queue.json` that can't be read is kept as `queue.json.bad` and the daemon starts empty. If only some of its jobs can't be read, a copy is kept there and the others load. If it can't be kept either, the daemon doesn't start.

| `state`       | Means                                                              |
|---------------|--------------------------------------------------------------------|
| `waiting`     | In line.                                                           |
| `cutting`     | A device has it, the daemon makes the cut to send it.              |
| `uploading`   | Sending the input to a device.                                     |
| `rendering`   | ffmpeg runs.                                                       |
| `paused`      | ffmpeg is paused.                                                  |
| `downloading` | Fetching the output from a device.                                 |
| `done`        | `temp` holds the finished output, waiting to be finished.          |
| `failed`      | `error`, and `log` (the tail of ffmpeg's stderr) in its jobs file. |

A failed job leaves no temp output, except with `move`.

| `error`       | Means                                                                     |
|---------------|---------------------------------------------------------------------------|
| `ffmpeg`      | ffmpeg failed.                                                            |
| `spawn`       | ffmpeg couldn't be started.                                               |
| `encoder`     | No device in the list can meet its `needs`.                               |
| `args`        | Only other devices could, and `args` names files or URLs of this machine. |
| `transfer`    | The input or the output couldn't be moved, `log` says why.                |
| `unreachable` | The devices that could render it stayed out of reach for `grace`.         |
| `headers`     | A restart lost its URL headers.                                           |
| `move`        | The output can't be moved to its place, `log` says why. `temp` stays.     |
| `gone`        | `temp` was gone before it was moved.                                      |

### jobs/<id>.json

`state`, `device`, `bytes`/`total` while moving files, `progress` (the last block of ffmpeg's `-progress` output as text, so Tachytome's `read_progress` reads it unchanged), `error`, `log`.

### devices.json

`{"version": 1, "devices": [...]}`, each entry: `name`, `addresses` (as sent), `address` (the one it is connected at, else null), `paired`, `state` (`offline`, `idle`, `busy`, `paused`, `unpaired`, `off`), `job` (id or null), `ffmpeg` (version string), `encoders` (names that passed the self test), `features`, `rtt_ms`, `last_seen` (unix seconds), `version` (of its daemon, null before 0.0.7 or when never connected), `warning` (`unreachable`, `too_old`, `too_new` or null).

- `job` is the first job of this machine's queue the device has, a farm may have several. A device with one is `busy`, also a farm that has room for more. `local` is also `busy`, without a `job`, while it renders for a host.
- `warning` is `unreachable` when the device is on and the last try to connect failed, `too_old` or `too_new` if that was because of its version, see Versions.
- `addresses` are tried in order on every connect, e.g. LAN, then VPN, the first where the device with the right key answers is used. With several, each gets 4 s instead of 10 s to answer.
- An address that gets better later isn't switched to until the connection drops.
- A device is its `name`: with new addresses it keeps its state and its job, and its connection if that address is still one of them. Of several entries with the same name only the first counts.
- `local` has no addresses.
- `unpaired` is a device with no key here, or one that no longer has ours. `paired` only says whether a key is stored here.
- A device's key is looked up by its `name` in the list, so that has to be the name it paired under, or got by `rename`.
- `ffmpeg`, `encoders` and `features` stay while a device is offline or off. After a restart a device that is still in the list has those of the last `devices.json` until it connects, `local` is probed again.
- `last_seen` alone doesn't rewrite the file, it is as fresh as the entry's last other change.

### guests.json

`{"version": 1, "guests": [...]}`, each entry a render of a host: `id`, `host`, `state`, `device` (which has it, `local` for this machine, else null), `progress` as in `jobs/<id>.json`. Written at most once a second, and only when it changed.
`state` is `receiving` (its input arrives), `waiting`, `sending` (to a device of this farm), `rendering`, `paused`, `done` until the host fetched it, or `failed`.

## Remote

Remote is off until the user turns it on, per machine, in `daemon/remote.json`, so a daemon without a client knows it too. A missing or broken file is off.
While it's off:
- Nothing listens, no device is dialed, and open connections, a pairing window, a request and a running pairing end at once.
- `pair`, `pair_code` and `ask` fail with `off` in `last`. `unpair` only deletes the key here.
- Keys and the device list stay. Devices show as `offline` without a warning, so `unreachable: stop` doesn't pause the queue.
- A job a device had goes back in line right away, one only devices can render waits.
- A render for a host goes on, the host fetches it once remote is on again.

### Firewall

`tachytome remote on`, and `tachytome pair` while remote is on, ask to let the port through when ufw or firewalld is on and has no rule from here yet, only at a terminal on Linux, with `never` to not ask again. `sudo` runs the commands, without it they are printed. Tachytome asks the same when remote is turned on, and in Devices while it's on.
Both add the same rule and share the record `firewall` in the state dir: `ufw <port>`, `firewalld <port>` or `never`. Tachytome's uninstaller removes the rule by it.

## Farms

A host connects to one machine, which has others render. With `tachytome farm on` a device puts its hosts' jobs into its own queue, where they go to the devices in its list like any job of its own. Off by default, a PC with devices of its own shouldn't pass on what others send it.

- It renders none of them itself unless `farm-renders` is on, see Options. `local` on or off is about its own renders only.
- Its own renders go first, those of hosts take what is left. Only a machine that also runs Tachytome has any.
- To the host it is one device with `slots`: how many of its jobs fit, those it has there included. The host uploads them one after the other and they render at the same time.
- Jobs of hosts aren't in `queue.json`. They are `Guests` in `work/`, with the device that has each.
- The input is stored on the farm and sent on, the output comes back the same way. A worker never talks to the host.
- Paused, only the farm's own machine stops rendering. A farm that renders nothing itself, or reaches no other machine, takes nothing new then and gives back what waits, like with a paused queue.
- A job no device in its list can be reached for goes back to the host after `grace`.
- It reads `device_list.json` when it starts, so it needs no client. `grace` is the default then.
- Turned off, it finishes what it has by itself, one at a time.
- Hosts before 0.0.7 don't know `slots`, they send one job at a time.

### Machines

A farm can be a device of another farm, or of a host that is one of its own devices. Its `status` lists the `machines` it can render on, so nobody has to guess what is behind it:

- Each has the `id` of its install, `via`, the ids of the farms on the way there, nearest first, `free`, and what it can do. A farm passes on the machines of another one with that one's id in front of `via`.
- A machine that can be reached in two ways counts once, with the shorter one. One whose `via` has the reader's own id is ignored, as that way leads back through it.
- An `offer` has `via` too: the id of the machine it was queued on and of the farms it came through. A farm whose id is in there, or whose way to a machine goes through one of them, doesn't get it. So nothing goes in circles.
- A host gives a farm a job only when one free machine there meets all of its `needs`.
- A machine that is a device of the farm it sends to can get its own job back, when no other machine is free. While its own `local` is on it renders before that, so then it only happens while another job is rendering there, and that machine isn't free.
- `encoders`, `features` and the other fields are still what all of them can do together, for hosts before 0.0.7.

## Pausing

A paused machine renders nothing, for itself or for a host, until it's resumed. The queue goes on without it, `tachytome pause-queue`, `P` and Tachytome's own pause are what stops all of it.
- `tachytome pause` stops at once. Its own render is frozen and goes on after `resume`, one of a host goes back to the front of that host's queue, so the next device takes it.
- `tachytome pause-when-done` takes nothing new and pauses once the render it has is done, one that is still uploading counts.
- `tachytome pause-queue` hands out nothing new, to no device, `local` included. Running renders finish, so it needs no `when-done`. What hosts sent a farm goes back to them unless it is rendering. It doesn't stop this machine from rendering for its hosts when it's no farm, that is `pause`.
- `pause-when-done` is for a machine that renders for others with nobody in front of it, `pause` would throw that render away.
- An output the host hasn't fetched yet stays, paused or not.
- It's kept over restarts in `daemon/pause.json`. `when_done` is kept as paused, a restart leaves no render to wait for.
- Resuming one paused render by itself works while the machine is paused.
- Hosts show the device as `paused`. It counts as in reach, so a job only it can render waits and doesn't fail.

## Options

`daemon/options.json`, for a machine without mpv: `version`, `farm_renders`, `on_restart`. `tachytome set` writes it and sends `options`, the daemon applies it within a moment. Without a file, or with a broken one, the defaults count.

| Option         | Default  | Does                                                                                                           |
|----------------|----------|----------------------------------------------------------------------------------------------------------------|
| `farm-renders` | `off`    | A farm renders its hosts' jobs itself too.                                                                     |
| `on-restart`   | `render` | What a restarted machine does with the jobs of hosts: goes on with them, or with `give-back` returns them all. |

## Scheduling

- One job per device at a time, `local` included, a farm takes as many as it says. A device renders either its own job or one of a host, whichever came first, a host whose job came too late puts it back in line.
- When a device is free, it takes the first waiting job that isn't held, isn't pinned elsewhere, doesn't wait for another one (see Shared files), and whose `needs` it meets. Devices that are on are asked in list order.
- A job no device in the list can meet, on or off, fails right away with `error: "encoder"`. One only devices that are off meet waits until one is turned on, one only offline devices meet waits for them and fails with `unreachable` after `grace`. That clock stops while the queue is paused.
- A job whose `args` name other files stays on `local`, see Jobs on devices.
- A device turned off gets no new job, it finishes the one it has.
- Until a device's capabilities are known, jobs wait for it.
- `queue_pause` stops handing out jobs, also those of hosts, it doesn't touch running ones.
- A device that's on but can't be reached is skipped with a warning in its `devices.json` entry when `unreachable` is `next`, and pauses the queue when it's `stop` and a job waits, once each time the device goes away, so resuming goes on with the others.

### Shared files

A job waits for every one before it that reads the file it writes, writes the file it reads, or writes the same file, by `reads` and `writes`. Jobs that only read the same file don't.
- It waits until that one is gone from the queue, so also while it's held, paused, or `done` and not finished yet.
- A `failed` one isn't waited for.
- Only jobs earlier in the queue count, so two never wait for each other. The other jobs go on past it.
- Its `unreachable` clock doesn't run meanwhile.

## Finishing

The daemon finishes a `done` job that has a `finish`, whether a player is open or not:

| Field           | What                                                                                   |
|-----------------|----------------------------------------------------------------------------------------|
| `output`        | Absolute path `temp` is moved to.                                                      |
| `trash`         | Program that trashes a file, as in Tachytome's `trash_path`. Missing trashes nothing.  |
| `trash_sources` | Whether the sources are trashed once nothing needs them.                               |
| `sources`       | `[{path, size, mtime, duration}]`, several for a join. A download's `path` is its URL. |
| `duration`      | Seconds of the output, for the stats.                                                  |

1. What is at `output` is trashed, then `temp` is moved there. Without `trash` it's only overwritten.
2. The render is added to `stats.json`, as `src/stats.lua` in Tachytome does. One in another `version` is left alone.
3. With `trash_sources` the sources go to `trash.json`.
4. `finished` is set. The job stays until its owner showed it and sends `ack`, or until the owner goes away.

- A held job isn't finished until `unhold`. A changed `output` is followed, also while it's being moved.
- One whose `temp` can't be moved is `failed` with `move`, and nothing is lost: `cancel` leaves `temp` there, `retry` moves it again.
- When only `output` is there, a daemon that died had moved it. Its sources stay and it isn't counted, as something else may have made it.

A job without `finish`, from an older Tachytome, is finished by a client:
1. The owner claims it if it's alive, otherwise the first client to see it.
2. A claimed job whose client goes away before `ack` is unclaimed.
3. `ack` drops it from the queue.

### trash.json

`version`, `items`: `[{path, tool, size, mtime_s, owner}]`, the sources that wait, and `trashed`: `[{n, path, ok, owner}]`, the last 32 that were trashed or couldn't be, `n` only goes up.

A source waits as long as any of these needs it, which is checked every second:
- A job reads it, also a `failed` one, or is going to write it.
- A player uses it, see Clients.
- A `queue-*.json` in the state dir reads it, the renders mpv does itself, also of one that crashed.

Nothing is trashed in the first 10 s after the daemon started, so players that run already get to say what they use.
One that changed or is gone is dropped. One whose folder is gone waits, its drive may come back. One that couldn't be trashed isn't tried again.

## Making

`make` is for players without Tachytome in them. The daemon runs Tachytome's own Lua on it, `src/engine.lua`, so a render is the same as one from mpv.

| Field                  | What                                                                                                     |
|------------------------|----------------------------------------------------------------------------------------------------------|
| `id`                   | Of the job too. Letters, digits, `-` and `_`, up to 48, a UUID is best.                                  |
| `at`                   | Where in the queue, as in `submit`.                                                                      |
| `file`                 | A path or URL. A relative path starts at `cwd`.                                                          |
| `mark_in`, `mark_out`  | In seconds, missing is the start or the end.                                                             |
| `cut_outs`             | `[{"from", "to"}, ...]` in seconds, parts to leave out.                                                  |
| `presets`              | Names of presets to load, later ones win.                                                                |
| `options`              | `{key: value}`, any option of Tachytome, wins over presets and configs.                                  |
| `output`               | The name or path to write to, missing is a name like in mpv.                                            |
| `title`, `headers`     | The title of a stream, and its `"Name: value"` headers.                                                  |
| `device`               | The only one to render on.                                                                               |
| `overwrite`            | The output may be there already.                                                                         |
| `accept_losses`        | The user knows what the container drops.                                                                 |
| `check`                | Only answers, see below.                                                                                 |
| `config`, `cwd`        | mpv's config folder instead of the usual one, and where relative paths start instead of the home folder. |

Options, presets and effects come from Tachytome's configs in mpv's config folder, and the defaults without any.

`answers/<id>.json` is written once the job is in the saved queue: `{"ok": true, "output", "name", "mark_in", "mark_out", "length", "turned_off"}`.
Else `{"ok": false, "code", "text"}`, `text` in the language of the `language` option, with `lines` for some. Codes:

| Code                | Why                                                                                     |
|---------------------|-----------------------------------------------------------------------------------------|
| `option`, `preset`  | There is no such option or preset.                                                      |
| `file`              | It can't be read.                                                                       |
| `marks`             | The marks leave nothing.                                                                |
| `render`            | These options can't render it.                                                          |
| `overwritten`       | A queued render is going to overwrite the file.                                         |
| `device`            | There is no such device.                                                                |
| `losses`            | The container drops what `lines` says, ask and send it with `accept_losses`.            |
| `exists`            | The output is there or a queued render writes it, ask and send it with `overwrite`.     |
| `headers`           | A restart lost the headers of the URL, send it again.                                   |
| `ytdlp`             | The file is a page and yt-dlp is missing.                                               |
| `download`          | yt-dlp couldn't download it, `text` has its error.                                      |
| `error`             | Something broke, the log says more.                                                     |

- Up to 4 are made at once, each on its own thread with a fresh Lua. `cancel` with the `id` ends one, it gets no answer.
- One is in `making/` until its job is in the saved `queue.json`, without its headers, so a crash or `stop` loses none. The next daemon starts it over.
- The daemon doesn't exit when idle while one is made, and its file isn't trashed.
- With `check` nothing is queued, the answer says what the render would be. For a page it's only `"page": true`, nothing is downloaded.
- Two with the same output made at once: the second one queued gets `exists`.

Tachytome's files are in the binary, `lua/tachytome/` is a copy `./sync-lua.sh <tachytome>` makes. `lua/host.lua` gives them the few functions of mpv they use.

### Describing

`describe` with `id` and optionally `presets`, `options` and `config` as in `make` answers `{"ok": true, "options", "presets"}`, all a UI needs to show them, in the language of the `language` option.

- `options` has those of a render, in the order of the config: `key`, `name`, `about` (lines), `section`, `section_name`, `type` (`boolean`, `number` or `string`), `value`, `default`, and for some `choices`, `min` and `max`. Values and ranges fit the chosen encoder.
- A choice has `value` and `name`, encoders also `about` and `note`, where it can be rendered when not here.
- `presets` has `name` and `options`, each with `key`, `name`, `value` and `shown`, the value as text.
- There is no estimate of the size or time, Tachytome has none either.
- `describe` and `make` with `check` never wait for others being made, up to 4 run beside them. They aren't kept over a restart.

### Joining

`join` with `id` and `files` makes one file out of several, without rendering. `auto` takes the first file and those of the others that overlap with it.
The answer is `{"ok": true, "file", "seams", "files"}`: where it is, the seconds where the next clip starts, and the files in it, in order. Else it's like the one of `make`, with `file` for one that can't be read and `join` for anything else.

- What two files that follow each other both have is only in there once.
- `make` with that `file` is a render of the clips: it's named like the first one, and they are trashed and counted, not the joined file.
- It's deleted once it's older than 10 minutes and nothing needs it, see Finishing. A player that shows it says so in its `clients/<n>`.

### Downloading

A `file` of `make` that's a URL ffprobe can't open is a page, and so is `ytdl://...`. yt-dlp downloads the part between the marks, with a few seconds around it, and the render reads that.

- Meanwhile the answer has no `ok`, but `"state": "downloading"`, `progress`, a block of ffmpeg's `-progress` as in `jobs/<id>.json`, and `duration`, the seconds it gets, 0 when that isn't known.
- The marks stay those of the page, in the request and in the answer. Without `mark_out` it's downloaded to the end.
- The title is the one of the page, unless the request has a `title`.
- The same part of the same page isn't downloaded again while it's there, e.g. to send a `make` again after `exists`. It's deleted like a joined file.

## Cutting

Local renders read the source, a device only needs the part the render reads. The daemon cuts that out with Tachytome's `src/extract.lua`, with stream copy and every timestamp kept, so `args` work on it unchanged.
It's made when a device takes the job, so nothing waits for a cut `local` won't use, and only jobs being sent take up disk space. No player has to be open.

1. A device takes a job with `cut_ext`, the job gets `cutting` and keeps the device busy.
2. The daemon writes the cut next to `temp`, as `<temp>_cut<n>` with that extension, and sends it.
3. The whole input is sent when it can't be cut exactly, the log says why.

- The cut is deleted once the job is done, failed, cancelled, replaced or has another one, and an unfinished one when the job goes back in line.
- A finished one is kept while the job goes back in line, the next device gets it too.
- Every cut has a number of its own, so the one of an edited job is never mixed up with the one before.

## Restarts

- `queue.json` is read back on start.
- A job left `rendering` locally goes back to the front as `waiting` and its temp output is deleted. If its ffmpeg still runs (pid and program name match), it is killed first.
- A `cutting` job goes back to the front too, its unfinished cut is deleted.
- A held job stays held only if its client is still there.
- A job on a device is asked about when that device reconnects, and goes back to the front if the device lost it or stays away for `grace`.
- A device goes on with a job whose whole input it has, rendering it from the start. Half an input, or a URL job with headers, is deleted, the host then gives it out again.
- A farm goes on with a job on the device that had it, and asks for it when that one connects. One that didn't have a device yet waits for one again.
- With `on-restart give-back` all jobs of hosts that weren't done go back to them instead.
- Nothing is rendered twice for long: a host that gave a job to another device meanwhile drops the old copy as soon as it connects.

## Capabilities

At start, and when the ffmpeg program's mtime changes, the daemon runs `ffmpeg -hide_banner -version`, `-encoders`, `-bsfs`, `-h bsf=noise` and `-h bsf=setts`.
The features are `setts`, for an ffmpeg that has that filter, and `drop`, for cut-outs: `noise` has the option `drop` and `setts` has `duration`, since FFmpeg 5.0. Daemons up to 0.0.7 don't report `drop`, so their device gets no cut-outs until it's updated.
Hardware encoders (`*_nvenc`, `*_qsv`, `*_vaapi`, `*_amf`, `*_videotoolbox`, `*_mediacodec`) are listed even without the hardware, so each one is tested with a one frame encode of `-f lavfi -i color=s=256x256` to `-f null -`, and only those that pass are reported.
`local` uses the program from `hello`, devices use `ffmpeg` from their `PATH`.
A device reports these to its host on connect and when they change.

## Wire format

- TCP, Nagle off. One connection per host and device pair, the host dials.
- Before encryption: the dialer sends `tachytome` + protocol version `u16` LE. The listener answers with its own. Both go on with the older of the two, see Versions.
- Then the handshake, then frames: `u32` LE length, then ChaCha20-Poly1305 ciphertext with a 64-bit counter nonce per direction. A frame that fails to decrypt closes the connection.
- Plaintext: `u8` message type, then the body. Control messages are JSON, file chunks are raw bytes after a small fixed header (job id, offset).
- A connection has 10 s to pair or to open its session. At most 32 that did neither yet are open, 8 from one address, more are closed right away and the host dials again.
- Every format carries a version from its first commit.

### Versions

Machines are updated one by one, so every release speaks a range of protocol versions, `oldest_protocol_version` to `protocol_version`.
- Fields and message types that an older one can ignore need no new version, unknown ones are skipped. Raise `protocol_version` for what an older one would get wrong, and only use it when both sides know it.
- `oldest_protocol_version` goes up only with a breaking change. Below it the connection closes after both hellos. The dialer learns which side is too old: the listener's version is under its own range, or it is newer and closed right away.
- Such a device is `offline` with the `warning` `too_old`, update it there, or `too_new`, update this machine. Pairing fails with the same words.
- 0.0.6 and older speak exactly version 1 and refuse any other.
- `status` has the `version` of the device's daemon, `daemon.json` this one's as `release`. Tachytome has the range of releases it works with in `src/version.lua` and says once which of the two to update.

### Handshake

`Noise_NNpsk0_25519_ChaChaPoly_SHA256`, with the 32 byte key from pairing as the PSK and the peer names in the prologue.

| Step           | Bytes                                                                          |
|----------------|--------------------------------------------------------------------------------|
| host -> device | The version hello, then `u8` kind `0`, the key id (16 bytes), the host's name. |
| device -> host | `u8`: `0` go on, then the device's name. `1` no key with that id, both close.  |
| both           | The two Noise messages, `u32` LE length + bytes each. The prologue is below.   |

The key id is `SHA-256("tachytome key id" ++ PSK)[0..16]`, so a changed hostname doesn't break a pairing. Names are `u8` length + bytes.
The prologue is `"tachytome session"`, the key id, the host's name, the device's name, as sent. Each side gives up after 10 s.

Mutual auth by knowing the PSK, forward secrecy from the fresh X25519 keys. Checked against the Noise test vectors.

### Messages

| `u8` type | Name     | Body                                                                                                                             |
|-----------|----------|----------------------------------------------------------------------------------------------------------------------------------|
| `0`       | `ping`   | 8 bytes the other side sends back.                                                                                               |
| `1`       | `pong`   | The ping's 8 bytes, the host gets `rtt_ms` from it.                                                                              |
| `2`       | `status` | Device to host, on connect and on change: `{busy, paused, slots, ffmpeg, encoders, features, id, version, machines}`, see below. |
| `3`       | `unpair` | Forget the key. The receiver deletes it and closes, the sender waits up to 5 s for that.                                         |

These move jobs, `H` is the host and `D` the device:

| `u8` type | Name       | Way    | Body                                                                                                      |
|-----------|------------|--------|-----------------------------------------------------------------------------------------------------------|
| `4`       | `offer`    | H -> D | `{id, args, size, input_ext, output_ext, grace_s, needs, via}`, for a URL `url` and `headers`, no `size`. |
| `5`       | `drop`     | H -> D | `{id}`: stop it and delete its files.                                                                     |
| `6`       | `pause`    | H -> D | `{id, paused}`                                                                                            |
| `7`       | `fetch`    | H -> D | `{id, bytes}`: send the output from byte `bytes` on.                                                      |
| `8`       | `received` | both   | `{id, bytes}`: how much of the file is written, after every chunk.                                        |
| `9`       | `end`      | both   | `{id, hash}`: that was the last chunk, `hash` is the BLAKE3 of the whole file in hex.                     |
| `10`      | `report`   | D -> H | `{id, state, bytes, progress, error, log}`, on connect for every job of this host and on change.          |
| `11`      | `listed`   | D -> H | Every job was reported, sent once per connection.                                                         |
| `12`      | `dropped`  | D -> H | `{id}`: it's gone, also when there was none.                                                              |
| `13`      | `chunk`    | both   | `u8` length + job id, `u64` LE offset, up to 1 MiB of the file.                                           |

- A `report`'s `state` is `uploading` (`bytes` is how much of the input is there), `rendering`, `paused`, `done` (`bytes` is the output's size), `failed`, or `refused` for an offer the device didn't take. `error: "busy"` puts it back in line, any other fails it.
- Several jobs can be on one connection, their files go one after the other.
- A sender has at most 4 MiB on its way that aren't `received` yet.
- After a `drop` the host ignores reports about that job and offers the device nothing until `dropped`, so an edited job is never mixed up with its old copy.

Unknown types and fields are ignored.
A `status` without `slots` has 1. `id` is the install id, `machines` is only there on a farm, see Machines.
An `offer` without `via` comes from a host before 0.0.7, the id its key was paired with takes its place.
A paused device is also `busy`, for hosts before 0.0.7. One that gives a render back reports it as `refused` with `busy`.

### Pairing

1. The device opens pairing (`tachytome pair`, or Tachytome's device list sending `pair_code`), and shows a 6 digit code, valid for 2 minutes.
2. On the host the user enters the device's address and the code.
3. The daemons run CPace over Ristretto255 (`CPACE-RISTRETTO255-SHA512`, initiator-responder, the host initiates), with the code as the password, then confirm with a MAC both ways.
4. The host sends a fresh 32 byte PSK and its id under the CPace key, the device stores them and answers with its own id, then the host stores the key, unless another device has that name, see pairing.json.

A wrong code closes the pairing window, so a code can be guessed once, not a million times. Checked against the CPace draft's Ristretto255 test vectors.

A device's name is its hostname, letters, digits, `.`, `_` and `-` kept, anything else becomes `-`, at most 63 bytes, `device` if empty. `local` is refused.
With remote on, the daemon listens on `TACHYTOME_PORT`, else `23800`, on IPv4 and, where the machine has it, IPv6.

| Step           | Bytes                                                                                                                              |
|----------------|------------------------------------------------------------------------------------------------------------------------------------|
| host -> device | The version hello, then `u8` kind: `1` pair (`0` is a session, see Handshake).                                                     |
| device -> host | `u8`: `0` go on, `1` pairing isn't open, `2` another pairing runs. Anything but `0`, both close.                                   |
| host -> device | `sid` (16 random bytes), `Ya`, `ADa` (the host's name).                                                                            |
| device -> host | `Yb`, `ADb` (the device's name), `Tb`. The window is used up from here, whatever comes next.                                       |
| host -> device | `Ta`, then the PSK + the host's id sealed with ChaCha20-Poly1305, key `SHA-512("tachytome psk" ++ ISK)[0..32]`, nonce 0, AD `sid`. |
| device -> host | The device's id sealed with the same key, nonce 1, AD `sid`, once the key is stored.                                               |

CPace inputs: `CI` is `"tachytome pair"`, `sid`, `ADa` and `ADb` as above. Fields are `u16` LE length + bytes. Each side gives up after 10 s.
A wrong tag closes the connection: the host reports `wrong_code`, the device closes the window.

### Pairing by request

Pairing without typing a code, the code stays for when nobody is at the device.

1. On the host the user picks a device's address, Tachytome sends `ask`.
2. Both machines show the other's name and the same 6 digit number. Tachytome asks right where the user is in mpv, not only in Devices.
3. Both users say if the numbers match. Two yeses pair them, one no, 2 minutes or a lost connection ends it. Nothing is stored before both said yes, and a yes can be taken back until then.

Both have to answer: someone in the middle shows each side a different number, so a side that didn't look would pair with them.

| Step           | Bytes                                                                                                             |
|----------------|-------------------------------------------------------------------------------------------------------------------|
| host -> device | The version hello, then `u8` kind: `2` request.                                                                   |
| device -> host | `u8`: `0` go on, `2` another request runs, or this one's user just said no. Anything but `0`, both close.         |
| host -> device | `Ea` (a fresh X25519 public key), the host's name.                                                                |
| device -> host | `Eb` (its own), the device's name, `C`.                                                                           |
| host -> device | `Na` (32 random bytes).                                                                                           |
| device -> host | `Nb` (32 random bytes). The host closes if it doesn't match `C`.                                                  |
| host -> device | After the host's yes: the PSK + the host's id sealed with ChaCha20-Poly1305, key `K`, nonce 0, AD `T`.            |
| device -> host | After the device's yes and the step above: it stores the key, then sends its id sealed with `K`, nonce 1, AD `T`. |

- `C` is `SHA-256("tachytome request commit" ++ Nb ++ Ea ++ Eb ++ both names)`.
- `T` is `SHA-512("tachytome request" ++ both version hellos ++ Ea ++ Eb ++ both names ++ Na ++ Nb)`.
- The number is the first 8 bytes of `SHA-512("tachytome request number" ++ T)` as `u64` LE, modulo 1000000, shown with leading zeros.
- `K` is `SHA-512("tachytome request key" ++ X25519(Ea, Eb) ++ T)[0..32]`. A shared secret of all zeros closes the connection.
- Fields are `u16` LE length + bytes, in the hashes too, where the labels, the hellos, `T` and the shared secret go in as they are. Everything up to `Nb` has 10 s.
- After the number an empty field from either side is a no. A side that runs out of time just closes.

This is Bluetooth's numeric comparison. The device is bound to `Nb` by `C` before it sees `Na`, and the host sends `Na` before it sees `Nb`, so nobody in the middle can steer the two numbers to match: one blind guess in a million per request, and both users still have to say yes.

- One request at a time, either way. After a no the device refuses new ones for 30 s, so nobody can keep asking.
- A request can come in while a code is shown, one that pairs closes the window.
- A stranger who can reach the port can make a request show up, nothing more.
- Names, ids and taken names work as with a code.

Requests: `ask` with `address`, `ask_answer` with `id` and `yes`.
`pairing.json` gets `request`: `{id, name, address, number, until, incoming, answered}` or null, `address` is null when `incoming`, `answered` is true after a yes here. `id` is random per request, an answer to one that's gone does nothing.
A request that ended before it had a number is only in the device's log, not in its `last`.
`tachytome pair` shows the code and a request that comes in, answered with `y` or `n`, for a device without mpv. On Windows it can't read the keyboard, there only Tachytome answers.

### Ids

`daemon/id.json`, `{"version": 1, "id": "<32 hex>"}`, 16 random bytes made on the first start. Peers learn it when pairing, inside the sealed messages, and keep it with the key.
- A peer that pairs again under an id that has a key gets the new key and keeps the name it has here, whatever its hostname or address is now. Nobody is asked.
- It says which install a peer is, it proves nothing, the code and the key do that.
- Without the file an install is a new one to everybody. A copy of the state dir has the same id, delete the file there.

### Keys

`daemon/keys/<name>.json`, `{"version": 1, "name": "<what the peer paired as>", "id": "<its id>", "psk": "<64 hex>"}`, mode `0600` in a `0700` folder, written to a temp name and renamed.

The name is only this machine's name for the peer, `rename` changes it here and the peer never learns. The key, the entry in `devices.json`, and the jobs on the device or pinned to it all take the new name.
- `name` and `id` are missing in files from before they were added, such a peer isn't recognized until it pairs again.
- An empty `to` resets it to the name the peer paired under, which the key file keeps.
- `to` has to be a name a device can have, see Pairing. One that is in the list or has a key already is refused, and nothing changes.
- It worked once `devices.json` shows `to`. Tachytome sends `rename` before a `devices` with the new name, otherwise that one is a new device without a key.
- A renamed device stays connected. A renamed host is disconnected and dials again, its jobs go on.

### pairing.json

`daemon/pairing.json`, rewritten on change, both for the device and the host side:
`version`, `code` and `until` (unix seconds) while a window is open, else null, `request`, see Pairing by request, `taken`: `{name, address}` of a device that waits for a name, or null, and `last`: the latest attempt either side, `{at, name, address, ok, error}` or null.

| `error`       | Means                                                                  |
|---------------|------------------------------------------------------------------------|
| `unreachable` | Couldn't connect, or no answer in 10 s.                                |
| `too_old`     | The other side's version is too old for this one, see Versions.        |
| `too_new`     | This one is too old for the other side.                                |
| `not_open`    | No pairing window open on the device.                                  |
| `busy`        | The device is pairing with another host, or just said no to a request. |
| `wrong_code`  | The code or the tag didn't match.                                      |
| `name_taken`  | Paired, but another device has that name.                              |
| `declined`    | A user said no to the request.                                         |
| `expired`     | Not both answered the request in time.                                 |
| `lost`        | The other side went away during one.                                   |
| `off`         | Remote is off on this machine.                                         |
| `failed`      | Anything else, the reason is in the log.                               |

On the host, pairing never overwrites another device's key. When the name is taken by one, the new key stays in memory, `taken` shows the device, and Tachytome asks:
- Overwrite: `pair_keep` with `to` the same name.
- Rename: `pair_keep` with another `to`, or `rename` the first device and then `pair_keep` with the same name. A `to` that has a key too is refused with `name_taken` in `last`, and the device still waits.
- Cancel: `pair_drop`. Another `pair` does the same.

Once stored, `last` is `ok` with the new name. A daemon that stops forgets a waiting key, the device then has to be paired again.
On the device's side nobody is asked: a host whose name another one has is called by its id in hex, until it's renamed. The log says so, `last` has the host's own name.
A taken name whose key has no id is replaced there, it may be the same host from before ids.

`tachytome pair` sends `pair_code` to the running daemon, starting a plain `tachytome` in the background if none runs, prints the code, in a terminal with the time it has left counting down, and waits for `last` to say paired (exit 0) or the window to close (exit 1).
`unpair` deletes the key here and tells the other side, whichever of the two is the host. A device in the list that isn't connected is dialed once for it, so Tachytome sends `unpair` before a `devices` without it.

### Liveness

Either side sends a ping after 5 s without traffic. 15 s without any frame counts as dropped and the host redials with backoff (1, 2, 4, then every 5 s).
A device keeps rendering while dropped. After `grace` seconds (Tachytome option, 60 by default) the host puts its job back at the front as `waiting`.
On reconnect the device lists its jobs, and the host cancels any it gave to another device, so a job never finishes twice.
The host's first frame is a ping. A second connection of the same host replaces the first once that ping arrived, a recorded handshake can't send it.
A device whose host is gone for `grace` drops an unfinished upload or a paused job, so it doesn't stay busy with it.

## Jobs on devices

1. The input is the cut, see Cutting, or the whole file. A URL input is sent as the URL and its headers, and the device fetches it itself.
2. Upload in 1 MiB chunks, one has to get through in 15 s. On reconnect the device says how many bytes it has and the host resumes there. The device checks the BLAKE3 hash of the whole file before starting.
3. The device fills `{input}` and `{output}` with paths inside `work/<id>/`. Arguments with other absolute paths, `..` or a URL other than the input are refused, except as the text after `-metadata`, `-referer` and `-user_agent`. The host checks the same and keeps such a job on `local`. The program is the device's `ffmpeg`, and it runs inside `work/<id>/`. Job ids are up to 48 letters, digits, `-` and `_`. Pairing a device trusts it to run ffmpeg as its user, nothing more.
4. ffmpeg runs with `-progress pipe:1`, the device forwards each block.
5. When done the device sends the output's size and BLAKE3 hash, and the host downloads it, resuming on reconnect, into `temp`, checks the hash, then marks the job `done`.
6. The device deletes the input once it rendered, and the rest when the host sends `drop`: on `ack`, on `cancel`, or when the job failed or went elsewhere. Without that, 7 days after it finished.

## Platforms

| Target                                 | Notes                                                                                                                |
|----------------------------------------|----------------------------------------------------------------------------------------------------------------------|
| x86_64 and aarch64 Linux, musl, static | Also runs in Termux on Android.                                                                                      |
| x86_64 and aarch64 Windows             | Windows subsystem, no console window. `pair` and usage print to the parent's console, cmd.exe doesn't wait for them. |
| x86_64 and aarch64 macOS               |                                                                                                                      |

Pause uses `SIGSTOP`/`SIGCONT`, and `NtSuspendProcess`/`NtResumeProcess` on Windows.

## Containers

`container/` has one image for both a device and a farm: the daemon built from source on Debian, with its ffmpeg, VA-API drivers and a font.

- `start.sh` turns remote on, the farm on or off by `TACHYTOME_FARM`, and becomes the daemon. It has no terminal, so it stays in the foreground and its log is the container's.
- `XDG_STATE_HOME` is `/state`, a volume. Nothing else is written but `/tmp`, so the root file system is read-only.
- It is root in the container without any capability, which rootless Podman maps to the user who started it.
- It uses the machine's network and `/etc/resolv.conf`. In a network of its own it got other name servers than the machine, which don't know the names of a VPN, and Podman's config can set some for every container.
- The name for pairing is the container's hostname, `compose.yaml` sets it, a random id would be forgotten with the container.
- `attach.sh` runs `tachytome` in it with `exec`. The restart policy would bring a daemon stopped with Ctrl+C right back, so it stops the container then, which it sees by the log line.
- `tachytome update` can't replace the program there and says how to build the image again.

## Updating

`tachytome update` replaces the executable it runs as, only when a person runs it. The daemon never looks for updates.

1. The address is the argument, else `url` of `source.json`, else GitHub. `source.json` is `version` 1 and `url`, the web address of this repo there.
   An address is stored once it has a release, so it's only needed to switch. Tachytome stores it when it downloads the daemon, and its installers do.
2. The tags come from the forge's API, GitHub, Forgejo or Gitea, or GitLab. The newest one with the same major version or 0 wins, a 0.0.x build takes 3.x.y.
   A tag without `SHA256SUMS` is still being built, it says so and takes the next older one that is newer than itself.
3. It asks at a terminal, Enter alone is yes, in a script and on Windows it goes on, there the shell keeps the keyboard.
4. curl downloads the file for this machine to `update.new`, which has to match `SHA256SUMS`. curl brings the system's certificates and proxy settings.
5. The new file replaces the old one in one step, through `sudo` when the folder needs root. Windows keeps the old one as `.exe.old`, a program that runs can't be deleted there.

A running daemon goes on as the old version until it restarts, so renders aren't touched.

## Releases

- The major version is Tachytome's: 3.x.y works with every Tachytome 3. Minor and patch are the daemon's own, it can release without Tachytome.
  A change that breaks an older Tachytome 3 waits for 4.0.0. The wire and file format versions are separate and only move when the format does.
- Until Tachytome 3.0.0 is out it is 0.0.x, test builds that promise nothing. Its 3.0.0 is released right before Tachytome's.
- `version` in `build.zig.zon` is the one place it is set. Pushing a tag with that exact version, e.g. `0.0.1`, runs `.forgejo/workflows/release.yaml`, any other tag fails.
- `zig build release` makes `zig-out/release/tachytome-<os>-<arch>` for every target above, `.exe` on Windows. The workflow attaches them, and `SHA256SUMS` last so a release that has it is whole, to the tag's release on Forgejo and on GitHub, one made by hand keeps its text.
- Tachytome downloads it from the server it was installed from, GitHub by default. Releasing there needs the `GH_TOKEN` secret on Forgejo, a fine-grained token with Contents read and write on this repo only.
