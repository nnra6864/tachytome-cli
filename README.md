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

| Command                     | Does                                                                    |
|-----------------------------|-------------------------------------------------------------------------|
| `tachytome`                 | Starts it or attaches to it, `p` pauses, `d` detaches, Ctrl+C stops it. |
| `tachytome remote on\|off`  | Lets paired machines connect, off by default.                           |
| `tachytome pair`            | Shows a code to pair with, or asks about a machine that wants to.       |
| `tachytome pause`           | Stops rendering here until `resume`, other devices go on.               |
| `tachytome pause-when-done` | Same, once the current render is done.                                  |
| `tachytome resume`          | Renders again.                                                          |
| `tachytome update`          | Updates it, from where it was downloaded or the address you add.        |
| `tachytome version`         | Prints its version.                                                     |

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
