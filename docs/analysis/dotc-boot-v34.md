# dotc-boot-v34.md — Defender of the Crown (disk 1 of 2) booting on Kickstart 1.3

> ANALYSIS track ("dirty"). Black-box observation of the real Kickstart 1.3 ROM running the game's first disk under
> Amiberry (2026-12-12). Behaviour only: no ROM address, no instruction listing, nothing taken from the game's code.
>
> **Legend**: **[O]** observed · **[D]** deduced · **[S]** assumed.

## 1. Setup

- Amiberry `--model A500` profile, cycle-exact, 512K chip + 512K slow RAM, no fast RAM. Disk 1 of the game in DF0;
  disk 2 not available. No input until the user step described in §2.
- dos's device list (read from RAM through the debugger while the game ran) holds a **DF1** node, added after the
  boot-time assigns (it sits after `Defender1`, SYS, LIBS, DEVS, FONTS, C, L, S in the newest-first list), so
  something on the game disk may have mounted it [O]. The emulated drive count was not checked. The game's disk-2
  requester says "in any drive" either way.
- Screenshots every 15-20 s (IPC capture of the emulated picture), each one looked at.

## 2. Timeline [O]

Times from the start of the emulator; after the user step, times from the double-click on the game icon.

| Time | Screen |
|---|---|
| 0-20 s | boot from DF0 (not captured: first picture at 20 s) |
| 20 s → 4 min | **Workbench screen**, title bar `Workbench release 1.2.` with the free-memory figure, one disk icon named `Defender1`, nothing else. Unchanged for 4 minutes: **the disk does not start the game by itself**; its startup-sequence ends in a Workbench (`LoadWB`) [D from the picture] |
| user step | double-click the `Defender1` disk icon: its drawer window opens (title `Defender`) with one tool icon, also labelled `Defender`; double-click that icon |
| +5 s | icon highlighted, Workbench still shown, free memory dropping (the program is loading) |
| +15 s | plain blue screen with the pointer, no title bar |
| +20 to +25 s | black screen with the credits text ("Master Designer Software in association with ... A Cinemaware Production") |
| +30 s | the game's title picture ("Defender of the Crown" on a stone wall), no requester yet |
| ≤ +52 s | dos's **`Please insert volume` / `Defender2` / `in any drive`** requester, on top of the title picture |
| +52 s → +158 s | the requester stays up, unchanged pixel for pixel; behind it only the title lettering changes colour from one capture to the next (colour cycling, so the game keeps running) |
| +186 s | left Amiga + B (the keyboard shortcut for Cancel; not confirmed that the key was taken): 10 s later the same requester is shown |
| ≈ +200 s | mouse click on `Cancel`: the requester's contents vanish at once (the window shows an empty black interior), and within 2 s the same requester is back, identical; still there at the last capture, +249 s |

Note (2026-12-12, `workbench-task-v34.md` §1.5.3): four later runs of this disk, one with no debugger,
showed the title bar as `Workbench Screen` with **no active window** until a click on the backdrop, after
which `Workbench release 1.2.` and the free memory appeared. The title seen at 20 s above therefore
depends on timing (whether `endcli` closes the CLI window before the backdrop opens) [D].

After Cancel the game asks again straight away (it retries the access to `Defender2:`, so each Cancel brings the
requester back) [D from the pictures]. No path into the game without disk 2 was found.

No click or key is needed between the game icon and the requester: the game asks for its second disk while its
title screen is shown. (The first appearance falls between the +30 s and +52 s captures.)

## 3. The disk-2 requester [O]

Read through the debugger from the live structures (public layouts), and on the pictures:

- **Volume asked for**: `Defender2` (body line 2), "in any drive". Positive gadget `Retry`, negative `Cancel`.
- **Screen**: the game's own custom screen, **lores 320 × 200, depth 5 (32 colours)**, which was then the **only screen**
  (the Workbench screen had been closed by the game). The game therefore points `pr_WindowPtr` at one of its
  windows on that screen [D: the requester lands on `win->WScreen`, `intuition-requesters-v34.md` §5.2].
- **Window**: at (0,0), 320 × 72, no title text (the game's window has none), borders L/T/R/B 4/11/13/2, DetailPen 0
  / BlockPen 1. The requester is 303 × 59 at (4,11).
- **Font**: topaz 8 (the screen's; presumably set by preferences on the game disk [S]). Gadgets 52 × 14 (`Retry`) and
  60 × 14 (`Cancel`), i.e. text width + 12 and font height + 6.
- **Pens**: identical to the probe of `intuition-requesters-v34.md` §5.2.2: fill pen 1, all texts pen 0 on BackPen 1
  in JAM2, requester frame and gadget inner boxes pen 0, gadget outer boxes pen 3.
- **Game palette at that moment**: colour 0 = black (`$000`), colour 1 = colour 2 = mid grey (`$777`), colour 3 =
  slightly darker grey (`$666`).
- **Readability**: the body and the `Retry`/`Cancel` texts are clearly readable, **black on mid grey**. The gadgets'
  outer boxes (pen 3, `$666` on `$777`) are faint; the inner boxes are black. The window's own gadgets (depth,
  sizing) use pens 0-2 and are visible in black and grey.
- The requester covers the top of the title picture (the word "Defender"); the rest of the title stays visible.

## 4. Notes for the implementation side

- A run that stops at an empty Workbench screen after 2 minutes is **expected** for this disk on the real ROM as well,
  provided the `Defender1` disk icon is shown: the game is started from the Workbench by the user.
- With the second disk missing, the expected end state is the title picture with dos's requester on the game's
  screen, in pens 0/1/3 of that screen's palette, readable as black on grey.
