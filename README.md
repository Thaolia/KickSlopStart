# KickSlopStart — a clean-room Kickstart 1.3 for the Amiga 500

*[Version française](README.fr.md)*

<p align="center"><img src="assets/logo/kss_logo.jpg" alt="KickSlopStart logo" width="320"></p>

KickSlopStart is an open-source reimplementation of the Amiga **Kickstart 1.3** ROM (34.5), written from scratch in
68000 assembly using **clean-room** methods. The image is **256 KiB, loaded at `$FC0000`** and runs on a plain
**68000**, and on a 68010 or 68020 (an emulated A1200 boots the Workbench 1.3 with AGA in OCS mode and 2 MB of chip
RAM). It is meant as a drop-in replacement for the original Kickstart on the A500/A1000/A2000. It boots in
emulators, and on a real A500 from the soft-kick disk below; booting it from an EPROM is a later goal.

This repository contains **no Commodore code** and does **not** ship the original ROM. Because the code was written
with an LLM that may have seen leaked Kickstart sources, this claim is checked by measurement rather than taken on
trust: see the [clean-room audit](docs/AUDIT.md) (binary comparison with the 1.3 ROM, source comparison with AROS,
review of the analysis notes, and the list of ROM data deliberately kept for compatibility).

## What works

All results below come from booting the ROM in an emulator (FS-UAE, Amiberry, vAmigaWeb and WinUAE in cycle-exact A500 mode), with
screenshots or serial output as evidence.

- **exec**: the full V34 function table, a preemptive scheduler, user-mode tasks, interrupt servers, resident
  modules, libraries and devices, semaphores and a memory allocator.
- **Devices and resources**: trackdisk (read and write, interrupt-driven DMA, internal DF0 and external DF1), timer
  (VBLANK and MICROHZ), keyboard, input, console, gameport (mouse), audio, cia, disk, misc, potgo, keymap (US and
  French AZERTY), expansion (Zorro II autoconfig), romboot.
- **Graphics**: graphics.library (views, copper lists, blitter, text, regions, GELs) and layers.library.
- **Intuition**: screens, windows with 1.3-style frames, gadgets (boolean, proportional), menus, requesters,
  AutoRequest, Preferences.
- **AmigaDOS**: dos.library with a BCPL runtime, an OFS filesystem handler (read and write), LoadSeg, the CLI and
  shell, RAM:, PIPE:, AUX:, NEWCON:, a disk validator, booting from a UAE hard disk (DH0:), and FAT12/16/32 volumes
  read-only.
- **Workbench 1.3.3** boots to its desktop: disk and drawer icons, Shell, menus, Info, Duplicate/DiskCopy, Clean Up
  and Preferences all work.
- **Software tested**: SetPatch 1.38, Ed, SysInfo, Holiday Lemmings (playable), Caesar, SimCity 1.2, The Secret of Monkey
  Island (disk 1), Scooby-Doo and Scrappy-Doo, Defender of the Crown (disk 1: credits, title screen and the request
  for disk 2, from both its Workbench 1.2 and its CLI releases). Demos: Batman Rises and Eon (first parts, from
  disk 1).
- **Action Replay MK III** (since v0.2.61): with the cartridge plugged in, the ROM boots normally, the freeze button
  opens the cartridge screen, and `x` returns to the frozen program (tested under Amiberry, with and without slow
  RAM).
- **HRTMon v2.37** (the freezer built into Amiberry/WinUAE): with the cartridge enabled, the ROM boots, the freeze
  key (Pause in Amiberry, Page Up in WinUAE) opens the monitor, `x` returns to the frozen program, and a reset boots
  again (tested under Amiberry and WinUAE).
- **ECS chipset (A500+)**: the ROM boots the Workbench 1.3.3 on an ECS Agnus and Denise with 1 MB of chip RAM, and
  treats the machine as an OCS A500, as 1.3 does: it writes no ECS register, and chip RAM is sized up to 2 MB
  (tested under Amiberry).

Known gaps and the detailed roadmap are in [`docs/PLAN.md`](docs/PLAN.md).

## Deliberate differences (not bugs)

A few things look different from the original Kickstart 1.3 on purpose. Please don't report them as bugs (see
[issue #5](https://github.com/Thaolia/KickSlopStart/issues/5)):

- **Colours**: the Workbench screen uses a CDE-like palette (Sun/Solaris purple background, cream, black text, slate
  blue) instead of the 1.3 blue, as suggested in [issue #24](https://github.com/Thaolia/KickSlopStart/issues/24).
  It shows at a glance which Kickstart is running.
- **Insert-disk screen**: instead of the hand holding a floppy, the KSS kitten logo, because I love cats, with
  "Insert disk in DF0:" and the build number of the ROM beside it. This is a capture of the screen as the ROM draws
  it (generated from `assets/boot_screen/kss_logo.svg` by `src/graphics/mk_bootscreen.py`):

  <p align="center"><img src="assets/boot_screen/insert_disk.png" alt="KickSlopStart insert-disk screen, as rendered by the ROM" width="704"></p>

- **Menus**: the check mark is a cat's paw print, and the Amiga-key symbol of keyboard shortcuts is a small cat.
- **Startup window**: the boot CLI window is called "AmigaSlopDOS".
- **Mouse pointer**: the ROM's own pointer is a different arrow from the original, filled in mauve instead of
  red. A Workbench disk still shows the pointer stored in its `devs:system-configuration`, as on the original 1.3.

## Power-on diagnostic

At a cold start (power on, or a reset that did not keep a valid ExecBase) KickSlopStart tests the machine before it
builds exec, and reports in **text** where the later Kickstarts flash a colour. The real 1.3 does almost none of
this: it only checks that 256 KB of chip RAM exist (green screen otherwise) and catches early CPU exceptions (yellow
screen). The tests, in this order:

| Line on the screen | What is checked |
|---|---|
| `Chip RAM   data, address, cells` | size (512 KB at least, up to 2 MB), the 32 data lines, the address lines, one long every 256 bytes with two patterns; every long is put back |
| `Agnus      beam counter` | the vertical beam position moves |
| `Agnus      blitter` | two one-word blits land in chip RAM and the blitter finishes |
| `Paula      INTENA, ADKCON` | both registers read back two bit patterns |
| `CIA-A`/`CIA-B timer A` | timer A counts down |
| `ROM        checksum` | the 65,536 longs of the image add up to `$FFFFFFFF` (end-around carry) |

The text screen appears as soon as the chip RAM has passed (it lives in that RAM) and goes away when every test
passes, about a quarter of a second later (an estimate from the instruction counts, dominated by the ROM checksum).
When a test fails, the screen stays, the power LED blinks and the **left mouse button restarts** the machine. The
failure is also written to the serial port (about 9600 baud), the place to look when nothing can be displayed.

The background colour of the screen tells the class of the first failure. With a chip RAM fault there is no RAM to
draw text in, so the colour alone is shown. The colours were chosen so that none can be mistaken for the official
code (dark grey, light grey, red = ROM, green = chip RAM, blue = custom chips, yellow = CPU exception, white):

| Colour | Meaning |
|---|---|
| dark purple shades (`$213`, `$324`, `$435`, `$326`) | coldstart running / tests passing |
| **magenta** `$F0F` | chip RAM fault, or less than 512 KB (no text: colour and serial port only) |
| **orange** `$F80` | Agnus, Paula or a CIA failed |
| **violet** `$70E` | ROM checksum wrong (a damaged or patched image) |
| **turquoise** `$0DD` | CPU exception before exec was ready; the screen gives the vector, the PC and the SR |

Denise is not tested: on an OCS machine its only readable register is the sprite and playfield collision register,
which needs a running display; a readable text screen is its test. The diagnostic does not run after a warm reset that keeps ExecBase (soft-kick, KickTag programs, reset-proof
RAM disks), since its RAM tests would overwrite what that reset preserves.

## Try it in your browser

**[Run KickSlopStart in vAmigaWeb](https://vamigaweb.github.io/#%7B%22kickstart_rom_url%22%3A%22https%3A%2F%2Fraw.githubusercontent.com%2FThaolia%2FKickSlopStart%2From%2FKickSlopStart.rom%22%2C%22mouse%22%3Atrue%2C%22startup_script%22%3A%22%28function%20t%28%29%7Btry%7Bif%28%21required_roms_loaded%29throw%200%3Bset_activity_monitor%28true%29%3Bset_memview_enabled%28true%29%3Bmemview_open_panel%28%29%3B%7Dcatch%28e%29%7BsetTimeout%28t%2C500%29%3B%7D%7D%29%28%29%3B%22%7D)**: the browser Amiga emulator starts with the latest released ROM instead of
its own. With no disk it stops on the insert-disk screen; insert an ADF of your own from vAmigaWeb's disk menu or by
dropping it on the window. The link passes the ROM through vAmigaWeb's `kickstart_rom_url` setting
(`https://vamigaweb.github.io/#{"kickstart_rom_url":"…"}`, URL-encoded); it also puts the mouse on game port 1
(`"mouse":true`) and, through a `startup_script`, turns on the activity monitor and opens the live memory view once
the emulator runs. The ROM comes from the `rom` branch
(`KickSlopStart.rom`), which the release workflow updates at each tag: browsers only let vAmigaWeb fetch a file that
is served with a CORS header, which `raw.githubusercontent.com` sends and release downloads do not.

## Download

Ready-to-use ROM images are published on the [Releases](https://github.com/Thaolia/KickSlopStart/releases) page. Each
image is built from the tagged source by a GitHub workflow (`.github/workflows/release.yml`, pinned toolchain), so it is
byte-identical to a local `make kick-prod` of the same commit; its SHA-256 is listed in the release notes, with the
commits since the previous release.

## Soft-kick disk (no ROM swap)

**Minimum: 512 KiB chip RAM plus 512 KiB of slow RAM, or 1 MiB of Zorro II fast RAM, or 1 MiB of chip RAM.** The soft-kick disk starts KickSlopStart on a
machine that keeps its own Kickstart in ROM (1.3, or 2.x/3.x). Each release comes with `KickSlopStart-<version>.adf`,
and the `rom` branch carries the latest one as
[`KickSlopStart.adf`](https://raw.githubusercontent.com/Thaolia/KickSlopStart/rom/KickSlopStart.adf). Build it with
`make adf` (`build/KickSlopStart.adf`).

### Using it

Boot the disk on the Kickstart in the machine: its bootblock loads KickSlopStart (256 KiB) and starts it.
KickSlopStart then shows its insert-disk screen: take the soft-kick disk out and insert the disk you want, and it
boots it. A reset (Ctrl+Amiga+Amiga) comes back to KickSlopStart, through the ColdCapture vector that the Kickstart
in ROM calls at reset; switching the machine off returns to the Kickstart in ROM. Without enough fast RAM, slow RAM
or chip RAM, the disk boots normally on the Kickstart in ROM.

### Zorro II fast RAM (first choice)

When an autoconfig board offers Zorro II fast RAM (`$200000`-`$9FFFFF`: an A500/A2000 memory board, an A600 or
A1200 trapdoor board), the disk puts KickSlopStart at the top of it. A reset de-configures such boards, so the disk
also records them in low chip RAM, and a small relay there gives them their addresses again before entering
KickSlopStart. The image takes 256 KiB of the board; chip RAM and slow RAM stay free for programs.

- Tested under emulation (Amiberry) on an A500 (2 MiB fast, with and without slow RAM), an A600 (1 MiB chip, 2 MiB
  fast) and an A1200 with a 68020, 68030 and 68040 (2 MiB chip, 4 MiB fast): first boot, Ctrl+Amiga+Amiga reset back
  into KickSlopStart, Workbench 1.3.3, with KickSlopStart itself and with Commodore Kickstarts as the host (1.3 on
  the A500, 2.05 on the A600, 3.0 and 3.1 on the A1200,
  [docs/analysis/softkick-fast-real-host.md](docs/analysis/softkick-fast-real-host.md)). Not tried yet on real
  hardware, feedback is welcome.
- Zorro II boards only, at most 8. With a Zorro III board (configured by a 2.x/3.x Kickstart) the disk falls back
  to slow or chip RAM; the Zorro II boards stay usable, but after a reset the Zorro III board is left unconfigured
  and hides any board behind it. Tested
  with up to three RAM boards, a RAM board with an Ethernet board, and a board shut up for lack of space.

### A500 with slow RAM

When slow RAM covers `$C00000` (an A500 with its A501 trapdoor expansion), the disk puts KickSlopStart there. It
takes the first 256 KiB of the slow RAM and the rest stays available; chip RAM is untouched. Tested on a real A500.

### A1200, or an A500 with 1 MiB of chip RAM (Relokick-style use)

Without slow RAM, the disk relocates KickSlopStart into chip RAM above 512 KiB, as high as a free 64 KiB-aligned
block allows (a 2.x/3.x Kickstart keeps its supervisor stack at the very top, so the image usually lands 64 KiB
lower). This covers an A500 with a 1 MiB Agnus and an A1200, which never has slow RAM. The image takes 256 KiB of the
chip memory programs can use: about 600 KiB stay free at the Workbench with 1 MiB of chip RAM, about 1.6 MiB with
2 MiB.

- Tested under emulation (Amiberry, WinUAE, cycle-exact or not) with a real Kickstart 1.3 (1 MiB chip, 68000), the
  A600 Kickstart 2.05 (68000, 1 MiB chip, ECS) and the A1200 Kickstart 3.0 (68EC020, 2 MiB chip, AGA), and a 3.1
  Kickstart; not tried yet on a real A600 or A1200, feedback is welcome.
- 68060: boots under emulation (3.0/3.1 Kickstarts and KickSlopStart as the host), seen by exec as a 68020 without
  FPU. Accelerator MapROM is not supported. On a 68040 the disk switches off the caches and the MMU that a 2.x/3.x
  Kickstart may have left on.
- The built-in IDE hard disk of an A600/A1200 is mounted ([docs/IDE-HARDDISK.md](docs/IDE-HARDDISK.md)), RDB
  partitions read and write, PC-formatted FAT12/16/32 cards read-only; PCMCIA is not supported. AGA machines run in
  OCS mode, as under a real 1.3.

### Relokick, MKick, SKick

These soft-kick tools cannot start KickSlopStart: they are made to load Commodore Kickstart files together with patch
or relocation data built for each exact Commodore ROM (SKick checks the ROM's checksum against its own tables, MKick
does not start a 1.3 Kickstart, Relokick ships its own patched 1.3). Use the soft-kick disk instead; it carries its
own relocation table, built from our sources (`src/softkick/mkreloc.py`). Relokick itself never re-configures
autoconfig RAM after a reset, which is why it places its copy in chip or slow RAM
([docs/analysis/relokick-v34.md](docs/analysis/relokick-v34.md)).

## Reporting a problem

Bug reports and compatibility reports are welcome as [GitHub issues](https://github.com/Thaolia/KickSlopStart/issues/new/choose).
The [reporting guide](docs/ISSUE.md) lists what to include (ROM version, emulator and memory configuration,
program, screenshot) and what must never be attached (the original ROM, its disassembly, Commodore sources).

## Why this project, and reusing it

For me this is an **educational project**: a way to learn how AmigaOS 1.3 works from the inside, and to see how far a
clean-room reimplementation written with an LLM can go when every step has to be proven in an emulator.

You are welcome to take it and **make your own Kickstart**. Change the colours, swap the cat for your own pet, add
features or fix compatibility. The code is under the MIT License, and the clean-room audit tools in `tests/` let you
check your own changes the same way.

## Clean-room method

The work is split into two tracks that never mix (see [`docs/CLEANROOM.md`](docs/CLEANROOM.md)):

- **Analysis track**: observes the original ROM (disassembly, probes, debugger) and writes **behaviour and ABI
  descriptions only** to [`docs/analysis/`](docs/analysis/). No instruction sequences are ever copied.
- **Implementation track**: writes `src/` from public documentation (RKRM, NDK, AutoDocs, `.fd` files), AROS as a
  read-only reference, and the analysis specs. It never reads the ROM or its disassembly.

## Identifying the ROM

Emulators and tools can recognise any KickSlopStart image, past releases excepted (v0.2.10 and earlier have no ID
block), without a hash list. This layout is stable:

| Offset | Bytes | Content |
|---|---|---|
| `$0C` | 4 | `$0022 $0005`: version 34.5, as on Kickstart 1.3 (programs check it; it is not our release number) |
| `$18` | 4 | ASCII `KSS!`: the fingerprint |
| `$1C` | 64 | NUL-terminated ASCII string, e.g. `KickSlopStart v0.2.11`: the release tag, or the short commit hash for an untagged build (`git describe` for a local one) |

The same block sits at the start of the image on the soft-kick disk. The rest of the header and the checksum are
those of a normal 256 KB Kickstart.

## Building

Requirements, all in the `PATH`:

- `vasmm68k_mot` and `vlink` (Frank Wille's assembler and linker, built from source)
- `romtool` (from [amitools](https://github.com/cnvogelg/amitools))
- `python3`

Installation instructions are in [`docs/HARDWARE.md`](docs/HARDWARE.md).

```sh
make             # build/kick13.rom       development ROM (includes the self-test harness)
make kick-prod   # build/kick13-prod.rom  production ROM (-DPROD=1, no test harness, no console copy on serial)
make verify      # checks the size (256 KiB) and that romtool reports is_kick = ok
make adf         # build/KickSlopStart.adf soft-kick disk (image linked at $C00000 + relocation table, -DRAMKICK=1)
make kick-a1200  # build/kick13-a1200.rom 512 KiB image for an A1200/A4000 ROM socket (the production ROM twice)
```

Use `build/kick13-prod.rom` for everyday use in an emulator. The development ROM also runs demo tasks and test
probes during boot.

For a French AZERTY keymap, set `KEYMAP_AZERTY` to 1 in `src/exec/exec.i` before building.

## Testing

The tests boot the ROM headless under Xvfb and check serial markers or screenshots. They need `fs-uae`, `Xvfb`,
`socat`, `xwd` and ImageMagick.

```sh
tests/boot_test.sh                       # boots FS-UAE and checks the serial log
WINUAE=/path/to/AppRun tests/adf_suite_winuae.sh build/kick13-prod.rom 120
                                         # boots every ADF in assets/test_adf/ in WinUAE (cycle-exact A500)
```

`tests/adf_suite_winuae.sh` looks for WinUAE in the `WINUAE` variable, or as `winuae` in the `PATH`. You supply the
disk images yourself; they are not included.

## Repository layout

```
src/exec/        exec.library, devices and resources
src/graphics/    graphics.library, layers.library, boot screen
src/intuition/   intuition.library
src/dos/         dos.library, handlers, CLI/shell, Workbench
src/rom/         ROM packer (padding, footer, checksum) and the M0 hello ROM
src/softkick/    soft-kick disk: loader bootblock, relocation table and ADF builders
docs/            plan, architecture, hardware/toolchain, clean-room rules
docs/analysis/   specs written by the analysis track
tests/           emulator harnesses and test programs
assets/          boot screen image; your own ROM and ADF files go here (git-ignored)
```

## Legal

- The original Kickstart ROM is copyrighted. It is **not** included and must never be committed. For analysis and
  comparison, put your own copy of `kick34005.A500` in `assets/`; it is git-ignored.
- Game and Workbench disk images are not included either.
- AROS is consulted as a reference only; none of its code is copied into `src/` (measured in
  [docs/audit/aros-similarity.md](docs/audit/aros-similarity.md)).
- Amiga is a trademark of its respective owner. This project is not affiliated with it.

## License

The code in this repository is released under the [MIT License](LICENSE). This covers only the files in this
repository; it grants no rights over the original Kickstart ROM, AmigaOS or any disk image.
