# tachytome-cli

Renders your [Tachytome](https://git.nnstdios.com/nnra6864/tachytome) cuts on your other devices.<br>
Cut on your gaming PC, render on your server, laptop or old phone, play without the render eating your frames.

## Usage

Tachytome's installer gets it for you. On a machine without mpv, take it from the releases, it only needs FFmpeg, Android works in Termux.

Turn remote on and keep it running on every machine that renders for others:

```sh
tachytome remote on
tachytome
```

Then add the machine in Tachytome's Devices, `s-s` `D`, and say yes on both. Where mpv isn't open, `tachytome pair` asks in the terminal.

| Command                          | Does                                                                                           |
|----------------------------------|------------------------------------------------------------------------------------------------|
| `tachytome`                      | Starts it and opens its panel: devices, renders, settings and the log. `q` leaves it running.   |
| `tachytome render <file>`        | Queues a render, `--from 1:05 --to 1:20`, `quality=30` and others work, see below.              |
| `tachytome remote on\|off`       | Lets paired machines connect, off by default.                                                  |
| `tachytome pair`                 | Shows a code to pair with, or asks about a machine that wants to.                              |
| `tachytome farm on\|off`         | Hands renders it gets on to its own devices.                                                   |
| `tachytome add <address> <code>` | Adds a device without mpv, with the code from `tachytome pair`. A name after it calls it that. |
| `tachytome remove <device>`      | Removes and unpairs it.                                                                        |
| `tachytome devices`              | Lists devices and what they do.                                                                |
| `tachytome pause`                | Stops rendering here until `resume`, other devices go on.                                      |
| `tachytome pause-when-done`      | Same, once the current render is done.                                                         |
| `tachytome resume`               | Renders again.                                                                                 |
| `tachytome pause-queue`          | Starts no new renders anywhere until `resume-queue`.                                           |
| `tachytome set`                  | Shows its options, `tachytome set farm-renders on` changes one.                                |
| `tachytome update`               | Updates it, from where it was downloaded or the address you add.                               |
| `tachytome version`              | Prints its version.                                                                            |

## Without mpv

```sh
tachytome render clip.mkv --from 1:05 --to 1:20.5 --output "my cut.mkv" quality=30
```

It uses your Tachytome configs, presets and effects. Any player or program can do the same, see [Your Own UI](https://github.com/nnra6864/tachytome/blob/master/wiki/en/own-ui.md).

## Render farm

One machine takes the renders and spreads them over the others, you only add that one in Tachytome:

```sh
tachytome remote on
tachytome farm on
tachytome add 192.168.1.21 123456   # the code `tachytome pair` shows on 192.168.1.21
tachytome add 192.168.1.22 654321
tachytome
```

It only hands renders on, `tachytome set farm-renders on` has it render too.<br>
A farm can have other farms as devices, and the PC you cut on.

## Containers

A device and a farm for Podman or Docker, FFmpeg included. `docker compose` works the same:

```sh
git clone https://git.nnstdios.com/nnra6864/tachytome-cli
cd tachytome-cli/container
podman compose up -d device   # or farm
./attach.sh pair              # shows a code to pair with
```

The first start builds it, which takes a few minutes.<br>
`./attach.sh` is `tachytome` in the container: alone it opens the panel, else it runs any command from the table, e.g. on a farm `./attach.sh add 192.168.1.21 123456`.

- `TACHYTOME_NAME=nas` in a file called `.env` next to `compose.yaml` names it, `TACHYTOME_PORT` changes the port.
- It uses the machine's own network, so its firewall has to let the port in, and names like those of a VPN work.
- For hardware encoders uncomment `devices` in `compose.yaml`.
- When a machine asks to pair, the panel shows its number, `y` accepts it.
- `git pull` and `podman compose up -d --build device` update it, without `--build` the old one keeps running. Pairings and renders are in a volume and stay.
- Podman without root starts it with the machine after `systemctl --user enable podman-restart` and `loginctl enable-linger`.

Addresses, firewall and everything else are in the [wiki](https://wiki.tachytome.nnstdios.com/master/en/devices/).

## Info

Zig 0.17.1

[CC0](https://creativecommons.org/publicdomain/zero/1.0/) licensed, do whatever you want with it, it's a gift.

# ☦

```
   Ὤ
 Ὁ   Ν
Ι̅Ϲ̅ │ Χ̅Ϲ̅
───┼───
ΝΙ │ ΚΑ
   ☦
```

Εἰς δόξαν τοῦ Θεοῦ<br>
*To the glory of God*

Τῇ Ὑπεραγίᾳ Θεοτόκῳ δόξα<br>
*Glory to the Most Holy Theotokos*

Δόξα τῷ Θεῷ πάντων ἕνεκεν<br>
*Glory to God for all things*

ΑΜΗΝ

☦
