# Architecture

## FAT volumes, read-only, in the ROM filesystem (2026-11-22)

Source: Microsoft's public FAT specification (fatgen103). Kickstart 1.3 has no FAT filesystem, so there was nothing to
observe on the ROM side. `ben-stockett/libfat` (MIT) was only read as a secondary reference (FAT32 BPB fields, ExtFlags);
none of its code was taken.

- Detection by content: `hnd_mount` (`src/dos/handler.s`) gives every partition whose first block is not "DOS\n" to
  `fat_mount` (`src/dos/fat.s`). A boot sector with a jump, the $55AA signature, 512-byte sectors and a consistent
  BPB mounts a FAT12/16/32 volume (type from the cluster count, as fatgen103 says). The context (`src/dos/fat.i`,
  about 1.5 KB with two one-sector caches) hangs from `HC_GEO+GEO_FAT`. `fat_unmount` frees it at the next mount and
  gives back `GEO_ROOT`.
- The six read entries of `ofs.s` (name to key, Examine, ExNext, open, read, seek) branch to `fat_*` when
  `ofs_isfat` says so. The handler keeps the rest: packets, gate, locks, volume node (`fat_mount` puts the name and
  date where `hnd_findvol` reads them), disk change. `hnd_modok` refuses every modification on a FAT volume with
  214, so DOS shows the usual "is write protected" requester. INFO comes from `fat_diskinfo`: sectors of the data
  area; used ones from FSInfo on FAT32, or from a count of the FAT when it is at most 256 KB.
- Keys: sector * 16 + index of an object's first directory entry (its first long-name entry when its long name is
  valid); the root is key 1. Examine and ExNext re-read the object from the key, so they stay stateless.
- Parent: the cluster holding the entry belongs to the parent's chain. The first cluster of that chain is the one
  whose "." entry names itself; otherwise the code walks back through the FAT, which is slow on a big volume and only
  happens for an object in the second or later cluster of a directory. The parent's key then comes from scanning the
  grandparent ("..").
- Names: VFAT long names checked by ordinal and checksum, UCS-2 to Latin-1 ('?' outside it). A long name is shown
  when it has at most 30 characters, otherwise the 8.3 name (with the NT lower-case flags). A lookup matches either
  name, ignoring case in Latin-1.
- Reads: sector by sector through the file state's buffer, or whole sectors of one cluster straight into the
  caller's buffer when it is word-aligned (one device request). Cluster chains are bounded by the cluster count and
  the directory walks by 65,536 entries. Dates: FAT local date and time to DateStamp. The read-only attribute shows
  as write and delete protection.
- `src/exec/ide.s`: on a unit without an RDB, block 0 is either a FAT boot sector (the whole disk becomes one volume)
  or an MBR whose primary FAT partitions (types $01, $04, $06, $0E, $0B, $0C) become `FAT0:`, `FAT1:`... The names
  differ from the RDB's DHn: so that a PC card on unit 1 cannot hide a partition of unit 0. Each partition gets a
  DosEnvec with one sector per cylinder (LowCyl/HighCyl = its first/last sector). Partitions ending beyond 4 GB are
  refused.
- Cost: about 4.1 KB of ROM (dev ROM 33,460 bytes free, production ROM 35,020).

## A600/A1200 IDE and FFS in the ROM filesystem (2026-11-22)

User-facing description and limits: [IDE-HARDDISK.md](IDE-HARDDISK.md); plan: [ide-a600-plan.md](ide-a600-plan.md).

- `src/exec/ide.s`: `scsi.device` 34, COLDSTART resident pri 10, not AUTOINIT. It adds the device only when the Gayle
  ID sequence at `$DE1000` reads `$D0`/`$D1`, so an A500 is unchanged. Software reset, IDENTIFY on units 0 and 1
  (words byte-swapped: ATA is little-endian, sector data arrive in disk order), PIO transfers polled in the caller's
  context under a signal semaphore, nIEN set and Gayle interrupts masked, LBA28 or CHS. io_Offset in bytes (4 GB).
- At its init it reads each unit's RDB (blocks 0-15) and gives every DOS\0-DOS\3 partition without PBFF_NOMOUNT to
  MakeDosNode + AddDosNode with priority -128: mounted, never booted from (strap's DF0: BootNode, pri 5, stays the
  boot device). Buffers are allocated, not on the boot stack.
- `AddDosNode` (`src/exec/expansion.s`) checks for dos.library with FindName under Forbid: OpenLibrary at cold start
  made the ramlib layer initialise dos's ROM resident, whose init starts the boot from inside InitCode.
- ROM filesystem: the type comes from the first long of the partition's first reserved block (`GEO_DOSTYPE`,
  bits FFS and INTL). FFS data blocks are raw and found through the header table and its extension blocks; the
  international modes use a Latin-1 upper case in the hash and name comparison. OFS reads still follow the data
  chain. id_DiskType stays `DOS\0` for all four types. The validator already worked from the tables.
- Bitmap memory is bounded: the write context keeps the key of each bitmap block (4 bytes per block) and a cache of
  at most 8 bitmap blocks (`OW_BMCACHE`, LRU, dirty flags), plus a free-block count computed in the checksum pass at
  mount and kept up to date. Evicted dirty blocks are written only after the root says "not valid" (`ow_dirty`), and
  the write-back writes the dirty ones before the root goes valid again, so the bm_flag protocol is unchanged. The
  validator clears then marks through the cache (slow on big partitions, bounded memory). Measured on a 1 MB-chip
  A600 profile: 836,112 bytes free with a 1.2 GB disk (535,056 when the whole bitmap was in memory).
- Test: `tests/ide_rdb_probe.sh <rom> <name> [a600|a1200]` builds an RDB disk with amitools (DOS\0-DOS\3, the OFS
  one flagged bootable), runs Workbench commands that read and write each partition, then compares the files and
  checks each partition with `tests/ofs_check.py` and `xdfscan` on the host. A ROM without the driver times out.

## Tall narrow bitmap copies (2026-11-16)

The rectangle blitter keeps the 64-word source-copy threshold for ordinary shapes. Copies at most two
words wide and at least eight rows high can use DMA from 16 total words: their CPU fallback would repeat
row addressing, source alignment and edge setup on every scanline. The existing CHIP-range, alias,
mask, phase and geometry checks remain unchanged. Wider small copies retain their CPU path.

This addresses the one-pixel columns used to rebuild a magnified view during focus selection and cursor-key
panning. COPYMIN adds masked/shifted one- and two-word cases across the threshold boundary, plus a timed
forty-column workload. Completed pan/selection frames are checked separately from input feedback;
[the independent latency report](analysis/dpaint3-zoom-latency-v34.md) records the official-ROM behavior.

## Repeated-source bitmap rows (2026-11-16)

`BltBitMap` treats a zero source `BytesPerRow` as a repeated caller-backed raster, rather than a zero-width
allocation. Source width and `Rows` metadata do not truncate the requested replication; the destination
retains its ordinary clipping. This matters when a one-row cursor image must be repeated into several rows.
The DMA rectangle engine accepts the same source representation: its negative source modulo returns the
fetch pointer to the same raster on each line. Existing CHIP-range, alignment, alias and destination checks
still precede DMA. Unsupported layouts retain the CPU path.

Distinct raw bitmap operations use the existing minterm-aware rectangle engines for Boolean combines as
well as copies. Non-copy combines become DMA candidates at 16 words; ordinary copies keep their 64-word
threshold. This avoids the per-byte truth-table cost in small magnification updates without changing pixels,
plane counts, RastPort state or blitter ownership. Zero-stride destinations and their traversal order are
outside this change.

The normal/quick Graphics `copymin` regression adds repeated-source rows with a declared source height of one,
all Boolean minterms, masks and aligned/odd CHIP/non-DMA storage. Separate five-plane OR workloads check both
full and small dirty-region combines. The independent reference observations are recorded in
[the zoom behavior report](analysis/dpaint3-zoom-stride-v34.md).

## Interrupt entry and exit with the 1.3 register frame (2026-11-15)

The level 1-6 autovectors (`src/exec/interrupts.s`) save only D0/D1/A0/A1/A5/A6, the frame of
`docs/analysis/exec-scheduling-v34.md` §2.6, instead of all fifteen registers. This relies on the AutoDocs
contract: every exclusive handler, server, CIA ICR vector and software interrupt preserves D2-D7/A2-A4. Each
handler is entered with A0 = `$DFF000`, A1 = `iv_Data`, A5 = `iv_Code`, A6 = ExecBase and D1 = INTENAR AND
INTREQR (§8). The common exit `intr_exit` resumes at once when the stacked SR has S set, when Forbid or Disable is
on, or when SAR is clear. Only when it reschedules does it pop the six registers and build the 66-byte frame that
`schedule_body` expects, removing the 68010+ format word there (`FRAME_IN`). The common path never tests
`CPU_FMT`: on a 68010 or later the format word stays below the frame and `RTE` takes it back.

Dispatch uses a constant `IntVects` offset per source (`INT_VEC`, `INT_SRC` macros, no `mulu`). Level 3 serves
BLIT, VERTB and COPER from one INTREQR read, its mask kept on the stack. The chain walker saves only A2/A3 and
reloads A0/A6 for each server. The M7e diagnostic stores (`VBL_INBODY`) exist in the dev ROM only; `VBL_IPL` is
gone. `INTEN` is tested in the same INTENAR read as the sources. The CIA ICR dispatch also uses an add/shift
offset instead of `mulu`.

The latency matters to programs that raise COPER on one line and busy-wait for the next. Bubble and Squeak
(issue #43) waits for line 75 after a COPER at line 74. Measured on `make kick-prod` from int3 entry to RTE (gdb
hardware breakpoints, VHPOSR), the 15-register path took 551 colour clocks (2 lines + 97), so the game never saw line
75. The new path takes 349 (1 line + 122): RTE comes about 56 colour clocks before the end of the next line.

A check build, `VASMDEF=-DIRQCHECK=1`, calls every handler and server with canary values in D2-D7/A2-A4 and
reports any change on the serial port (`IRQCHK code=... regs=...`, count at `$7E0`). It is not part of the dev or
prod ROMs. Its overhead is too large for Bubble and Squeak's line wait.

## Shifted bitmap-copy streaming (2026-11-09)

The row-copy engine shared by BltBitMapRastPort, ClipBlit and BltBitMap specializes source-copy minterm `$C0`
when source and destination bits have different byte phases. Disjoint rows use one fixed source shift, masked
first/last bytes and unmasked middle bytes. Equal address parity permits two output bytes per longword source
fetch; mixed parity retains byte accesses, including odd addresses and strides. The final edge fetch bounds
the lookahead. Aliasing row ranges retain the original forward-copy behavior; other minterms and constant
planes retain their existing paths. No RastPort state or blitter ownership changes are introduced.

DSS's module display copies a large panel from a narrow backing bitmap to a destination at a different bit
phase. Its old per-byte setup dominated playback CPU time. The native `test-graphics-copyshift` fixture uses
authored pixels and independent complete-buffer fingerprints, then checks that the panel copy fits comfortably
within a playback update interval. Both CHIP and non-DMA memory are covered.

## Byte-aligned bitmap restores (2026-11-09)

`BltBitMap` and `BltBitMapRastPort` normalize the unused low minterm nibble before choosing CPU
copy paths: the masked rectangle has A=1, so `$C0` through `$CF` all copy B to D. DPaint III uses
`$CC` for its five-plane curve-preview restore; dispatching it through the generic Boolean engine made
each preview wait several seconds. `ClipBlit` inherits the corrected dispatch through its existing calls.

`BltBitMapRastPort` also copies eligible disjoint byte-aligned rectangles with advancing row pointers,
computed row modulos and register blocks. Every enabled plane is validated before the first write.
Overlapping ranges, constant planes, shifted edges and unsupported geometry retain the existing engine.
Odd strides or different source/destination parity use byte copies; equal odd parity starts with one byte
before aligned transfers. The optimization uses the CPU in both CHIP and non-DMA memory, retains the
existing pending-blit barrier and layer locking, and preserves RastPort state. No new DMA ownership is added.

Native `test-graphics-copymin`, in both Graphics test groups, checks authored per-pixel fingerprints through
all three public APIs, all 256 minterms, masks, clipping, aliasing, constant planes, alignment and row tails.
Its five-plane restore benchmark includes `WaitBlit`, verifies the final pixels, and gates both absolute
latency and equivalent-minterm timing. The behavioral reference is [the curve-preview report](analysis/dpaint-curve-preview-v34.md).

## Polled mouse coordinates without move messages (2026-11-09)

Mouse movements wake the Intuition input task whenever screens exist, even when no application subscribes to
MOUSEMOVE or sets REPORTMOUSE. The task maintains Screen/Window mouse coordinates before checking message
subscriptions. Programs such as DPaint III poll those fields while drawing; filtering the movement before this
maintenance left their stroke position frozen until another button event. Gesture/menu tracking continues to
request movement handling, and the existing message gates still control which applications receive MOUSEMOVE.

The native `test-intuition-mousepoll` regression injects a held-button rectangle and checks coordinates in the
screen, active window and an inactive window under all four REPORTMOUSE/MOUSEMOVE combinations. Button
notifications remain intact, and move messages appear only when both flags are enabled.

## Client-supplied line minterms (2026-11-09)

Draw's line-mode DMA and CPU engines honor stored per-plane minterms rather than regenerating pen operations.
This makes DPaint III's XOR rectangle-tool crosshair erase itself when drawn again. The CPU engine decodes
separate operations for original pattern bits one and zero; INVERSVID is encoded in the minterms and is not
applied to the pattern a second time. Pen-based axis fills and the private solid-line engine are selected only
when each enabled plane's solid-pattern operation agrees with its foreground pen. Custom operations use the
general line engines, without depending on the pending RectFill pen fix. Existing cursor, first-dot and phase
updates remain intact. Native `test-graphics-linepens` checks independent pixel fingerprints in CHIP/non-DMA
memory, axis directions, all octants, custom operations, patterns, masks, layer translation, odd planes and
restoration after drawing XOR lines twice.

## Blitter drawing acceleration (2026-11-04)

`src/graphics/draw.s` accelerates eligible contained solid Draw segments with Agnus line mode in all
eight octants, preserving direction-dependent Bresenham ties and the RastPort updates. Horizontal solid lines
bypass the direct line-mode path and keep the less expensive generic row fill (or eligible rectangle DMA).
One-row spans below the DMA size threshold are rejected before saving the blitter setup frame. Solid rectangle fills
(also SetRast and eligible horizontal/vertical Draw calls) use constant A, masked first/last words, and C/D
read/modify/write. Rectangles need at least 64 word-rows and must fit OCS's 64-word by 1024-row limits; zero
width/height encodings represent those maxima. Common solid Draw calls return before the last plane completes;
CPU raster consumers wait before accessing the result. FreeRaster, screen-plane release, owned layer bitmap
release and GEL-buffer release also wait before handing memory to the allocator. Rectangle and mask operations
remain synchronous.

Every enabled plane must be word-aligned CHIP memory, with an even row stride. Disabled planes are ignored.
The shared blitter semaphore is attempted while the layer lock is held; contention falls back to CPU rendering
without waiting or releasing another task's ownership. Each blit uses the A1000 dummy BBUSY read and waits before
reprogramming the registers. Synchronous engines wait before DisownBlitter; the common Draw path can leave its
last plane in progress. Neither path sets BLTPRI.
Patterned/ONE_DOT/COMPLEMENT-continuation lines and lines crossing clipping bounds retain the CPU engine;
patterned fills, small rectangles and unsupported memory/geometries retain their existing CPU paths. Layer
translation and ClipRect selection precede acceleration, including SMART backup BitMaps.

`BltBitMap` also recognises source-independent minterms (clear, set, invert and preserve; low nibble ignored
as in the CPU engine). After clipping to both BitMaps, it computes the valid common-depth plane mask and
return count, then sends modifying operations through the rectangle engine with a temporary layerless
RastPort. This avoids source-row snapshots, temporary allocation and per-byte Boolean evaluation for layers'
clear-on-exposure operation. It also accelerates non-DMA destinations through the rectangle engine's CPU
fallback. Other minterms retain the existing bitmap engine and overlap handling.
Solid rectangle DMA and the CPU engine share per-plane minterms. RectFill uses the RastPort's stored values;
private solid Draw, SetRast and ScrollRaster fills derive their own operations from their explicit pen/mode inputs.

### Client-supplied rectangle minterms (2026-11-09)

RectFill snapshots the eight RastPort minterms before walking the ClipRects. Both solid DMA and CPU solid,
monochrome-pattern and multicolour-pattern rendering use that snapshot. This preserves application-supplied
operations that differ from FgPen/BgPen/DrawMode: DPaint III's format chooser selectively XORs one plane while
leaving another untouched. Recomputing the operations from its pen fields erased selected labels instead.
SetRast, ScrollRaster's background strips and solid Draw spans retain their explicit pen-derived operations.
ClearEOL/ClearScreen synchronize their temporary foreground pen through SetAPen. Internal gadget/menu ghost
drawing synchronizes its temporary pen fields without changing line state, then restores the client's minterms.
The source-independent BltBitMap fast path also initializes the minterms of its temporary RastPort.
`test-graphics-rectpens` checks independent expected pixels in CHIP/non-DMA RAM, patterns, masks, guards and state;
`test-intuition-menufont` also checks disabled gadget/menu rendering.

`make test-graphics` and `make test-graphics-quick` run `tests/drawblit.s` on the production ROM. Full buffer and
RastPort comparisons cover the hardware paths and fallbacks; five native benchmarks enforce a 1.25x speed gate.
See `tests/README.md` for reproduction and measurements. Register programming follows the public Commodore
[Amiga Hardware Reference Manual, chapter 6](https://www.ikod.se/wp-content/uploads/2020/08/Amiga_Hardware_Reference_Manual_3rd_Edition.pdf),
especially line-mode setup and OCS size encodings; no proprietary ROM was read or run for this implementation.

## Clock rendering update (2026-11-05)

Clock's short solid strokes use a direct checked drawing path instead of constructing the generic drawing and
pattern frames for every call. It preserves the V34 cursor, first-dot and layer pattern-counter rules, including
draws completely outside a damaged region. Disjoint ClipRects are rejected before a CPU pixel walk. Existing
caller-owned layer locks are reused. For an idle blitter and a stroke of at most 64 pixels, one brief Forbid
span protects the ownership/setup sequence; interrupts remain enabled. A pending earlier blit selects the
normal ownership path, so a long preceding DMA cannot extend that scheduler guard. Existing caller blitter
leases and other tasks' ownership are preserved. Semaphore ownership, nesting and queue fields use named
SignalSemaphore layout constants from `graphics.i`.

AreaEnd can generate pure polygon crossing masks, fill them and complete their edges with the blitter (one line
blit per edge, set up in registers by `ae_dmawalk`). Crossing errors retain the CPU's rounding convention; descending exclusive fill of crossings shifted left one pixel
implements its left-inclusive/right-exclusive spans. Unpatterned masks are composited in one BltTemplate.
The unpatterned compositor preserves the solid-rectangle mode operation: INVERSVID JAM1 and INVERSVID
COMPLEMENT keep the destination; INVERSVID JAM2 uses the background pen; the other modes select normal
pen output or mask inversion. Saved pens, mode and flags are restored.
Large CHIP masks are cleared by DMA. Non-DMA or odd masks retain word/byte CPU paths; patterned fills retain
their original semantics. Mixed ellipse/line lists can start edges at an implicit origin outside the computed
mask bounds, so they retain the original bounds-checked crossing walk and CPU prefix fill. Caller-owned update
regions can reject wholly invisible areas before building a scratch mask, while retaining outline/cursor state.

The native suite covers small strokes, all octants and modes, shifted templates, mask alignment, clipping,
borrowed blitter ownership and Forbid nesting. A separate exec test verifies that public allocations prefer
priority-0 Zorro fast RAM over priority-minus-5 slow RAM, while CHIP requests still select CHIP.

The unchanged Workbench Clock was measured from program entry and through a resize refresh. Rendering improved
substantially, but exact original-ROM speed parity has **not** been reached. The reference's logical display is
200 lines while this ROM's PAL default is 256, despite both emulators using a PAL beam. Input-matched checks and
the remaining gap are recorded in `tests/README.md`; original-ROM observations are isolated in
`docs/analysis/clock-performance-v34.md`.

## Low chip memory map (2026-11-05)

| Region | With slow RAM | Chip RAM only |
|--------|---------------|---------------|
| `$0`-`$400` | CPU vectors | CPU vectors |
| `$400`-`$800` | chip MemHeader (`$400`), self-test scratch, low-RAM variables (`$500`-`$800`, zeroed at coldstart) | same |
| `$800`-`$1000` | cushion, in no MemHeader | unused, in no MemHeader |
| `$1000`-`$14AA` | **chip heap** (`LOWHEAP_LO`) | exec jump table + ExecBase (`$1276`) |
| `$1500`-`$2500` | chip heap (the multi-header self-test region `FTEST_LO`/`FTEST_HI` until the self-test ends) | self-test region, then a margin below the supervisor stack |
| `$2500`-`$3500` | chip heap (boot stack only until phase 3 of coldstart) | supervisor stack |
| `$3500`-end of chip | chip heap | chip heap |
| bottom of slow RAM | jump table + ExecBase (`$C00276`, or `$C40276` for the soft-kick image) + slow MemHeader | - |
| top 4,096 bytes of slow RAM | supervisor stack (ExecBase `SysStkLower`/`SysStkUpper`) | - |

With slow RAM the supervisor stack sits at the top of slow RAM as on 1.3 (memory-budget-v34; 1.3 uses 6,144 bytes
there, we keep our 4,096: the deepest supervisor stack seen over a whole Workbench 1.3.3 session with a Shell was
under 1 KB). Coldstart sets `SysStkLower`/`SysStkUpper` and moves SP there as soon as `slow_probe` has answered (the
boot stack is empty at that point); the scheduler launch and RemTask(self) reload SP from `SysStkUpper`. After the
memory self-test and before `kick_reserve`, `add_low_chip` (`memory.s`) lowers the chip MemHeader's `mh_Lower` to
`$1000` and `Deallocate`s `$1000`-`$3500` into it.

Two constraints from real programs shaped this, both found while validating it:
- **One chip MemHeader.** A separate low-chip header (pri −11, after the main one) made Sanity-Arte crash (not
  traced; most likely it walks the MemList expecting 1.3's single chip header, which would be the last node).
- **A cushion above the low-RAM variables.** Bubble Bobble allocates a 512-byte chip block and loads SP with its
  *start*, so its stack runs below the block. With the heap extended down to `$800` the block landed at `$8E0` and
  its stack overwrote the low-RAM variables (black screen); with the heap starting at `$1000` the block lands at
  `$10xx` and the stack stays inside `$800`-`$1000`. 1.3's heap starts at `$420`, so no program can rely on low chip
  staying free, but this one relies on something harmless sitting below its first chip block.
- **The `$9D8` read by L:Shell-Seg is the program's own, not a DOS field (2026-11-06).** When the 1.3 Shell adds an
  alias at the end of its alias list (the first `alias` of `S:Shell-Startup` at each NewShell: the list is a local
  of Shell-Seg, empty at start), it compares the new name with the name field of the nil node, i.e. the longword at
  absolute address 4 (`AbsExecBase`), used as a BSTR: `$C00276 << 2` wraps to `$9D8`. The same happens on 1.3 with
  slow RAM (same ExecBase). A length byte of 0 there (our cushion, never allocated) makes the compare say "not equal"
  and the alias is inserted normally; a 0 compare would make Shell-Seg free the nil node, so `$9D8` must not hold a
  word `$0009` or a string matching the alias name.

Without slow RAM nothing is added: ExecBase stays in low chip (the top of chip belongs to the intros), the
`$1500`-`$2500` margin keeps a supervisor stack overflow away from it, and the free `$800`-`$1000` would put the
first chip block right above the low-RAM variables again.

## ROM model (Kickstart 1.3, 256K)

- Image of **262,144 bytes**, loaded at **`$FC0000`** (also mapped at `$0` on reset via the OVL overlay).
- Reset header in the first 8 bytes: longword `$0` = initial SSP (`0x11114EF9`, ROM-ID word
  `0x1111` + opcode `0x4EF9`), longword `$4` = initial PC = coldstart address (`$FC00D2` on an
  authentic ROM; `RESET` instruction `$4E70` at `$FC00D0`).
- Two more fixed offsets, imposed by the Action Replay MK III cartridge (2026-11-15,
  [freezer-cartridge-ar3.md](freezer-cartridge-ar3.md)): the first access to `$8` after a reset is the vector fill
  loop `move.l a1,(a0)+` / `dbra d1` with the `dbra` at `$FC0144` (`VEC_FILL_AT`), and `ar_reentry` sits at
  `$FC0240` (`AR_REENTRY_AT`), where the cartridge may enter after finishing that loop. Both are checked at
  assembly time; zero padding fills the gap between them.
- ID block (not in a Commodore ROM, README "Identifying the ROM"): `$18` = ASCII `KSS!`, `$1C` = 64-byte field
  holding a NUL-terminated version string. `boot.s` reserves it zeroed; `mkrom.py --id` writes `KickSlopStart
  $(KSS_VERSION)` before the checksum (Makefile: `git describe`, release workflow: the tag or short SHA). A stamp
  file `build*/kss_version` re-runs mkrom when the version changes. The rest of `$18`-`$CF` stays zero.
- Footer (container format, see amitools): checksum longword at `taille-0x18`, size field at
  `taille-0x14`, 8 words `0x0018..0x001F` at `taille-0x10`. Valid checksum = sum of the longwords
  (carry folded back) equal to `0xFFFFFFFF`. **Not verified by the OS before V37**, but required by the tools.
  KickSlopStart checks it in its power-on diagnostic (below).
- **Power-on diagnostic (2026-11-14, `src/exec/diag.s`, README "Power-on diagnostic")**: right after the overlay is
  switched off, coldstart's first vector fill points vectors 2-47 at `diag_anyvec` (vector shown as 0; the loop the
  Action Replay MK III recognises, see "ROM model"); after ColdCapture, `diag_vectors` points vectors 2-47 at one `bsr.w dg_exc` stub each (the stub's address gives the vector), so a CPU
  exception before `init_ints` shows a turquoise text screen (vector, PC, SR). On the cold path only (`.eb_cold`,
  before the CLRMEMs, which then clear what it wrote), `diag_run` tests the chip RAM non-destructively from `$4000`
  (size by 256 KB steps against a mirror or a missing block, data lines, address lines 2^2..2^n, one long every 256
  bytes), then draws a 640 x 200 one-plane text screen in low chip (copper list `$3800`, plane `$4000`, `font8x8`)
  and tests Agnus (beam, two one-word blits), Paula (INTENA/INTENAR, ADKCON/ADKCONR audio bits), the CIAs' timer A
  and the end-around-carry ROM sum. All pass: DMA off, BPLCON0 `$0200`, registers as found (INTENA clear, ADKCON
  and CIA CRA restored, timer counters reloaded from the `$FFFF` latch) and the boot goes on; the dev ROM prints the
  report and `DIAG OK` on the serial port, the production ROM prints only failures. A failure keeps the screen (its
  background = the first failed class: orange custom chips, violet ROM; chip RAM magenta with no screen), blinks
  the LED and restarts through `RESET` + coldstart on the left mouse button. Test builds: `-DDIAG_FAKE=n`
  (`tests/diag_probe.sh`). The coldstart progress colours are purple shades (`C_BOOT1-3`) instead of red, blue and
  cyan, which the later Kickstarts' code reads as errors.

## Resident modules (ROMTags)

The OS builds itself through a scan of resident modules (struct `Resident`, matchword `0x4AFC`) in
**decreasing priority** order. The 24 modules of 34.5 and the ABI details are in
`docs/analysis/` (analysis track). Summary of the init order:

`exec`(120) → `expansion`(110) → `potgo`/`keymap`(100) → `cia`(80) → `disk`/`misc`/`ramlib`(70) →
`graphics`(65) → `keyboard`/`gameport`(60) → `timer`(50) → `audio`/`input`(40) → `layers`(31) →
`console`/`trackdisk`(20) → `intuition`(10) → `alert.hook`(5) → `mathffp`/`workbench.task`/`dos`(0) →
`romboot`(-40) → `strap`(-60).

Custom-chip ownership (which module writes which Agnus/Denise/Paula register and bit, interrupt dispatch,
acknowledge rules) on the official ROM: `docs/analysis/custom-chips-v34.md`; its §7 lists where `src/`
differs.

## `src/` structure (clean track)

| Folder | Planned contents |
|---------|---------------|
| `src/rom/` | M0 hello-ROM (`start.s`) + `mkrom.py` (padding + footer + checksum) |
| `src/softkick/` | soft-kick disk: loader bootblock (`bootblock.s`), relocation table builder (`mkreloc.py`) + ADF builder (`mkadf.py`), see build pipeline step 3 |
| `src/exec/` | exec.library, split into modules linked by vlink: `exec.i` (constants/ABI), `boot.s` (header/reset, coldstart, ExecBase, init_task, publish, selftest), `lists.s` (lists + Enqueue/Insert/RemHead/RemTail), `memory.s` (Allocate/Deallocate, multi-header AllocMem/FreeMem, AvailMem, AllocAbs, TypeOfMem, AddMemList, AllocEntry/FreeEntry), `library.s` (Open/Close/Forbid/Permit/Disable/Enable with yield-on-reschedule, jump table; **`OpenLibrary`/`CloseLibrary`/`OldOpenLibrary`**: opening by name = Forbid + walk of `LibList` for that name, the first node whose `lib_Version` >= the requested version **as signed words** is opened (a too-old node does not stop the walk) through its Open/-6 vector with A6 = A0 = D0 = base, A1 = D1 = name, and its D0 is returned as is; exec never touches `lib_OpenCnt`; the ramlib layer (base name, ROM resident, `LIBS:`) only for a name with no node at all; `CloseLibrary(NULL)` returns 0, exec-messages-io-v34 §4), `tasks.s` (AddTask, FindTask, signals, Signal waking blocked tasks + requesting a reschedule if higher priority, SetTaskPri), `ports.s` (AddPort/RemPort under Forbid, AddPort empties `mp_MsgList` and does not set `ln_Type`; M7d: PutMsg/GetMsg/ReplyMsg INTERRUPT-SAFE = Disable/raw_enable, atomic vs an IRQ that touches the same MP_MSGLIST; PutMsg action = `mp_Flags AND 3` with a NULL `mp_SigTask` = queue only: Signal (bit modulo 32), Cause, nothing, or a call of the routine in `mp_SigTask`; ReplyMsg without a reply port = NT_FREEMSG; exec-messages-io-v34 §1), `io.s` (OpenDevice/CloseDevice/DoIO/SendIO/CheckIO/WaitIO/AbortIO, Add/RemLibrary, Add/RemDevice: DoIO/SendIO write the whole `io_Flags` byte and leave `ln_Type` to the device, which marks a request it keeps pending NT_MESSAGE; OpenDevice clears `io_Unit`/`io_Error` before the device's Open and leaves `io_Device` set when it fails; AddLibrary/AddDevice run the SumLibrary step when LIBF_SUMUSED is set: word sum in the upper half of `lib_Sum`, a wrong sum without LIBF_CHANGED = dead-end alert `$81000003`; exec-messages-io-v34 §2-§4, probe `tests/exec_msgio_probe.sh`), `interrupts.s` (init_ints + level 1-6 autovector/TRAP handlers sharing a **common prologue** (`INT_ON`: the 1.3 frame D0/D1/A0/A1/A5/A6 only, at the **native** IPL since M7e) and a **common epilogue** `intr_exit` (ExitIntr; the full 66-byte frame is built only when rescheduling, 2026-11-15); M7f: the autovectors are UNIFORM — `int2_dispatch`(PORTS)/`int3_dispatch`(level 3)/`int6_dispatch`(EXTER) dispatch by number with a constant offset per source (`INT_VEC`) -> server chain; the round-robin decision is `sched_server`, a server of the VERTB chain; M7g: `int3_dispatch` decodes `INTREQR` and dispatches EACH pending level-3 source (COPER/VERTB/BLIT); M7c: **user-mode** tasks on a **shared SSP**, `dispatch` **relocates** the context frame SSP↔user stack and saves the per-task nesting, `dispatch_in` rte's into user mode; voluntary switch via `trap #0`/`#1`; **deferred dispatch flag** consumed by `intr_exit` at IRQ exit when a server sets `AttnResched`; M7e: critical section of the switch raised to a **brief IPL7** = re-entrancy gate of the lists, instantaneous vs INTENA's propagation delay; dispatcher by number `SetIntVector`/`AddIntServer`/`intr_chain_walker`, M7b), `resident.s` (ROM scan of the ROMTags → pri-sorted `ResModules`, `FindResident`/`InitResident`/`InitCode`), `libinit.s` (`MakeLibrary`/`MakeFunctions`/`InitStruct` — lib/device creation, AUTOINIT path), `resident.s` also adds `AddResource`/`OpenResource` (both under Forbid; AddResource does not set `ln_Type`, OpenResource ignores D0); **`cia.s`** (`cia.resource`: 1st real resident module — ciaa/ciab + PORTS/EXTER server `cia_server`, resource base in IS_DATA, + ICR dispatch), **`timer.s`** (`timer.device`: 2nd real resident, AUTOINIT device + VBLANK unit + MICROHZ unit via CIA-B/INT6), **`trackdisk.s`** (`trackdisk.device` — **B1/M6t**: 2nd device, ROMTag AUTOINIT pri 20 → DeviceList; `Open` validates the unit number (DF0-3 → io_Unit = unit area, io_Device = base, OpenCnt++; unit ≥ 4 → OpenDevice failure io_Error/io_Device=0); `BeginIO` (**B4/M6w** then **multi-track M6z**: handles **`CMD_READ`** — converts the byte offset into (track, sector) via `bloc=offset/512`, `piste=bloc/11`, `secteur=bloc%11`, loops over EACH touched track via td_read_track+td_decode_track, copies up to the end of the track and advances → a request CROSSING a track boundary is served in several reads; guards `IOERR_BADLENGTH` (offset/length multiples of TD_SECTOR) and `TD_DISKBYTES` (bound); other commands → IOERR_NOCMD; **ReplyMsg if non-quick** written but only the QUICK path is proven for now — the non-quick one will be exercised by a real `DoIO` in C); units = placeholders → Unit+MsgPort in B2. **B2/M6u**: `td_read_track0` reads a raw MFM track from DF0 — CIA-B DDRB=$FF + PRB motor/select DF0 (latched via the SEL0 edge), spin-up (DSKRDY poll with timeout), **Paula disk DMA** (ADKCON WORDSYNC, DSKSYNC=$4489, DSKPT, DSKLEN×2), poll `INTREQR` DSKBLK with timeout; registers/bits in `disk.i`. Writes ONLY CIA-B PRB (MICROHZ/M7a timers intact). **B2b/M6x**: `td_read_track(n°)` seeks first — recalibration to track 0 (step OUT via DSKDIREC until DSKTRACK0) then step IN up to the target cylinder + side-select (DSKSIDE according to track&1) → reads any track; `td_decode_track` returns the decoded track no. (seek oracle). **B3/M6v**: `td_decode_track` scans the $4489 syncs, decodes each sector (odd/even combine `((odd&$55555555)<<1)|(even&$55555555)`), checks the header AND data checksums (XOR of the MFM longs & mask), stores the 512 bytes by sector no. → 11 sectors decoded+verified, sector 0 = bootblock "DOS\0"; algorithm locked by a Python round-trip), **`strap.s`** (`strap_boot` — **M6r**: SCAFFOLD of the boot decision; returns 0 = no bootable volume → the caller **routes** the display of the insert-disk screen through this decision; `FindName(trackdisk)` + CMD_READ + validation/execution of the bootblock will come in increments B/C); linker script `kick.ld`, `execmisc.s` (complementary V34 exec LVOs: SetFunction, Cause/SOFTINT, Alert, SuperState...) |
| `src/graphics/` | graphics track (M4+): `graphics.i` (OCS display registers derived from `CUSTOM`: COP1LC/COPJMP1/DIW/DDF (overscan 352×272)/BPLCON0/1/BPL1-2MOD/BPL1PT/COLOR00-01 + DMACON bits; boot screen dimensions), `gfx.s` (`gfx_display_init` — **M6s**: allocates 4 chip bitplanes, UNPACKS the **insert-disk screen** into them (KSS kitten logo on Workbench purple, 352×272×4 = 16 colours, overscan, ByteRun1 in the ROM; `gfx_boottext` then writes "Insert disk / in DF0:", "KickSlopStart" and the build number of the ROM ID block in topaz 8), sets up BitMap/ViewPort/View/ColorMap(16), `FindName("graphics.library")`, then `MakeVPort`/`MrgCop`/`LoadView` **through the jump table** → the copper list (4 plane pointers + 16 colours) is GENERATED by the ABI; restores `a6`=SysBase. M4a/M4b/M4c2 history: 1-plane striped screen, replaced here by the image), **`graphics_lib.s`** (`graphics.library` — ROMTag AUTOINIT pri 65 → `MakeLibrary` into `LibList`, **M4c1**; **M4c2** display engine, **M6s**: `MakeVPort` made **GENERIC** — emits one BPLxPT pointer per plane (depth) + `cm_Count` colours COLOR00.. → supports 1 plane/2 colours as well as 5 planes/32 colours; `MrgCop` merges → `v_LOFCprList`, `LoadView` installs COP1LC + `DMACON`), `mk_bootscreen.py` (Pillow pipeline generating the insert-disk screen data: the user's SVG logo `assets/boot_screen/kss_logo.svg` rasterized at 1 unit = 1 pixel (M/h/v/z paths, nonzero rule) onto 352×272, colour 0 background $A9C, colour 1 black for the text, the logo's distinct colours reduced to 14 → 4 planar bitplanes → ByteRun1, **self-checking** (planes and unpacking); outputs `bootscreen.br1` + OCS palette + reference PNG `kss_boot_ref.png`) + `bootscreen_data.s` (GENERATED: palette + `incbin bootscreen.br1`). VISUAL discriminant (number of unique captured colours); proof by elimination (RED `BOOTSCR_ONE_PLANE`); **`draw.s`** (WB step 6): drawing primitives in a RastPort (Move/Draw/RectFill/SetRast/WritePixel/Text/ScrollRaster...), clipping by the bounds of `rp_Layer`; fills by `dr_rect` (once per ClipRect and per plane, longs/words) and segments by `dr_line` (Bresenham with incremental address), "string" path of Text in all modes, BltTemplate by fixed operation per plane, see probes `tests/drawcheck.s` (pixels) and `tests/drawperf.s` (timing) |
| `src/intuition/` | intuition track (M5+): `intuition.i` (V34 `IntuitionBase` layout — stable 1st-generation fields: `ib_LibNode`/`ib_ViewLord` (embedded View = the "ViewLord")/ActiveWindow/ActiveScreen/FirstScreen/Flags/Mouse/Seconds/Micros; `INTUITIONBASE_SIZE`=80; LVO `ViewAddress`=-294), **`intuition_lib.s`** (`intuition.library` — resident module ROMTag AUTOINIT pri 10 → `MakeLibrary` into `LibList` (NT_LIBRARY branch), **M5**: Open/Close/Expunge skeleton + `ViewAddress` (vector 49) returning `&ib_ViewLord`). SERIAL discriminant (marker M5I); proof by elimination (RED `M5I_BAD_VIEWADDR`). **`screens.s`** (WB step 6): OpenScreen/CloseScreen/OpenWorkBench/GetScreenData, drawn OpenWindow/CloseWindow (RastPort + pseudo-layer per window); `requester.s`/`pointer.s`: clickable insert-disk requester and pointer accumulator |
| `src/dos/` | dos track (M6+): `dos.i` (layout of `DosLibrary`/`RootNode`/`DosInfo` (dosextens.i) + **BPTR** convention (`addr>>2`) + `DateStamp` + LVO `DateStamp`=-192; scaffold `DL_DISHADOW` = raw DosInfo APTR for BPTR self-check without dereferencing), **`dos_lib.s`** (`dos.library` — resident module ROMTag AUTOINIT pri 0 → `MakeLibrary` into `LibList`, **M6**: Open/Close/Expunge skeleton + initfunc that allocates RootNode + DosInfo **separately** via AllocMem (long-aligned, required for BPTR), wires `dl_Root` (APTR) and `rn_Info` (BPTR), + `DateStamp` (vector 32) filling (0,0,0) "clock not set" (faithful to V34) and returning the pointer. Deliberate clean-room deviation: C-style init instead of the original BCPL glue — observable ABI reproduced, not the mechanism). Deferred: packets/LoadSeg/handlers, Open/Read/Lock, strap/trackdisk, insert-disk screen. SERIAL discriminant (marker M6D); proof by elimination (RED `M6D_BAD_BPTR`). **`ofs.i` + `ofs.s`** (**D1**: read-only OFS — INTERNAL filesystem machinery, NO BCPL packets/handler = D3): `ofs_read_file(name, dest, max)` reads a file by name by walking root@880 → hash table (hash `h=(h*13+toupper(c))&$7FF`, idx=`h%ht_size`) → header (BCPL name, sec_type ST_FILE, first_data, hash_chain) → chain of OFS data blocks (type 8, data_size, next, data @+24), via trackdisk `CMD_READ` (M6z). Case-insensitive; validates type/sec_type/block bounds before each read; capped loops (anti-hang). Format locked empirically on a test ADF. SERIAL discriminant (marker **D1**, size==1024 + multi-block markers); proof by elimination (RED `OFS_NO_DATACHAIN` → size 488). **`loadseg.s`** (**D2**: LoadSeg — INTERNAL machinery, no packets = D3): `dos_loadseg(name)` → BPTR seglist | 0, `dos_unloadseg(BPTR)`. Loads a "hunk" executable from the OFS (via `ofs_read_file`), allocates one segment per hunk, copies the contents, **applies the HUNK_RELOC32 relocations** ($3EC; $3FC/SYMBOL/DEBUG → clean failure), builds the BPTR seglist (`[taille][next BPTR][contenu]`, BPTR → block+4, contents at `(BPTR<<2)+4`). Hunk format locked empirically. SERIAL discriminant (marker **D2LOADSEG**, emitted by the loaded+relocated code running from RAM); proof by elimination (RED `D2_NO_RELOC` → reloc not applied → pointer to low RAM → marker absent), `ofswrite.s` (OFS writing: creation, stream, deletion, renaming, Info) |
| `src/resources/` | cia, disk, misc, potgo, keymap |
| `src/devices/` | timer, keyboard, gameport, input, audio, console, trackdisk |
| `src/libs/` | expansion, graphics, layers, intuition, mathffp, dos |

## Build pipeline

1. **Main ROM** (`make kick`): `vasmm68k_mot -Fvobj` assembles each exec module into a relocatable
   object, then `vlink -b rawbin1 -T src/exec/kick.ld` links them at `$FC0000` into a raw image.
   **Load-bearing order**: `boot.o` is passed first → its CODE carries the reset header at `$FC0000`.
2. **Production ROM** (`make kick-prod`): same pipeline with `-DPROD=1` (`PROD` flag in
   `src/exec/exec.i`, default 0 protected by `ifnd` → override without editing the source). Objects isolated
   in `build/prod/`, image `build/kick13-prod.rom`; the dev ROM stays **byte-identical**. The `ifeq PROD`
   gates of `boot.s` remove the **RUNTIME harness** from the boot path: M7 demo tasks
   (`task_h/l/s/timer/port/fa/fb`, spinners), D3 test clients/drivers (echo `d3a`, fs-driver `d3b`,
   `d3c_client`, `d3d..d3j` — they read test files absent from a real disk), proof probes
   (VERTB tail server `vbl_tail`, COPER source), M7d port stress (neutralised via `ifne PROD`). The dev ROM's
   level 6 proof source (CIA-B timer A one-shot re-armed by `m7_int6_probe`, ~2.8 kHz) stops once "M7D PORTS OK"
   and "M7E IPL OK" are out (2026-11-22): left running, it took about half the CPU of polled work (the IDE RDB run
   took 1173 s on the dev ROM against 554 s on the production ROM; 533 s since).
   **Kept**: the whole real OS — `build_reslist`+`InitCode` mounts ALL the real modules (the "M4 scan"
   covers the whole ROM, not only demo residents), CIA-B/MICROHZ timer, live gameport, DF0: mounting
   (OFS handler + DeviceNode), con_handler, the keyboard feeder (run by the intuition input task), strap (floppy
   boot OR insert-disk screen), Initial CLI.
   The final hand-off (`RemHead(TASKREADY)`+`dispatch_in`) is generic; in prod the system idles via
   `.d_idle` instead of spinners. `kick-prod` **removes the harness, adds no OS capability**: booting
   a complete game remains a separate milestone (identical dev/prod — see the Lemmings smoke test in the ledger).
3. **Soft-kick disk** (`make adf`): `make kick-ram` builds the production image with `-DRAMKICK=1`, linked at
   `$C00000` (`src/exec/kick-ram.ld`, objects in `build/ram/`, image `build/kick13-ram.bin`). In that image
   `ROMBASE`/`ROM_BASE` (ROMTag scan range, EXEC_SVC test of `priv_handler`, the diagnostic's ROM sum) is
   `kick_base`, a symbol of the linker script rather than an `EQU`, so the assembler never folds or shortens an
   instruction for one base; `SLOW_RSV` is 256 KB, reserved only when the image lies at `$C00000` (`SLOWLO`, a
   boot-time test since `kick_base` is a link symbol): `slow_probe`, the slow ExecBase and the cold-path clear then
   start above the image, and an image in chip or Zorro II RAM leaves the whole slow RAM to the system. `make kick-ram` then links the same objects at `$100000` (`build/kick13-ram2.bin`) and
   `src/softkick/mkreloc.py` diffs the two: every difference must be a longword holding an image address moved by
   the base delta (the footer checksum aside), otherwise the build stops; it writes the offsets as word gaps
   (`build/kick13-ram.rel`, about 1200 entries) and checks that applying them to the first image gives the second.
   At each boot the image sets `ExecBase->ColdCapture` to its `coldstart`, or to the relay when it lies in Zorro II
   fast RAM (below). `src/softkick/bootblock.s` (boot code, run by the Kickstart in the machine):
   - first, Zorro II fast RAM (`place`, `$200000-$9FFFFF`): `AllocAbs` of 256 KB from `$9C0000` down in 64 KB steps;
     the relay area (`RELAY_LO-RELAY_HI`, `$C00-$FFF`, `src/exec/relay.i`) is taken first when free, so that the 64 KB
     chip buffer cannot lie there; the image is read through that buffer (`CopyMem` into fast RAM), the table read,
     the image checked as linked and relocated; then `record` writes the host's Zorro II boards (expansion.library
     `FindConfigDev`, chain order, at most 8: `cd_Rom`, slot, `cd_Flags`) into the buffer, with no record when the
     boot code itself lies in the relay area; in Zorro II space a board left out (Zorro III, more than 8) or no
     record refuses the placement. `go`, in supervisor mode with interrupts and DMA off, pushes and
     switches off a 68040's caches, MMU and transparent translation (a 2.x/3.x host may leave them on), copies the
     record (when there is one) to `RELAY_LO`, clears `$4` (the image starts cold) and jumps to the reset PC;
   - with slow RAM covering `$C00000-$C3FFFF` (`TypeOfMem`): reads blocks 2..513 into a chip buffer, checks the
     `$1111` header, the reset PC and the Kickstart sum, writes the board record after the image (Zorro III boards
     left out) and a copy of `go` after the record; that copy (slow RAM may hold the running system and the boot
     code) copies the image to `$C00000` with interrupts and DMA off, the record to the relay area, and jumps to the
     reset PC (`go` tells the two cases apart by the reset PC: at `$C00000` or above, the image is still in the
     buffer);
   - otherwise, with `MaxLocMem` >= 1 MB: the same `place` from `MaxLocMem - 256 KB` rounded down to 64 KB down to
     `$80000` (a 2.x/3.x Kickstart with chip RAM only keeps its supervisor stack at the top), with the record too,
     which then skips non-Zorro II boards: the image's expansion.library rebuilds the host's boards on this first
     boot, then clears the record's magic (after a reset its own ConfigChain finds them);
     relocation adds `load address - $C00000` to each listed longword and rewrites the footer checksum; `CacheClearU`
     on V36+ before `go`;
   - otherwise it boots the disk normally.
   When the image already runs (ColdCapture is the reset PC of a `$1111` image at ColdCapture - `$D2`, or the relay
   entry `RELAY_LO+$100` with the record's magic) the boot code fails with `KSS_RESIDENT`: the strap shows the insert-disk screen and boots the next disk inserted.
   Image side (`if RAMKICK` only, dev/prod ROMs byte-identical): `init_memory` skips the image when sizing chip RAM
   (the probe would write into it) and leaves its 256 KB out of the chip free list (a chunk below, a chunk above
   when it does not end the chip), MaxLocMem staying the real chip size; the cold path clears chip RAM only up to
   `MAXCHIP`, below the image; the diagnostic's halt reboots through `alert_reboot` (the Kickstart in ROM, then
   ColdCapture), since the overlay that RESET turns back on may hide chip RAM.
   Image in Zorro II fast RAM (`relay_arm`, `relay`, `exp_replay`): a reset de-configures the autoconfig boards, so
   the RAM holding the image is gone when the Kickstart in ROM calls ColdCapture. `relay_arm` copies the relay code
   to `RELAY_LO+$100` when the bootblock's record names this image, and ColdCapture points there. The relay (no
   stack) gives each recorded board its slot again (`ec_BaseAddress`, low nibble then high; shut-up boards shut up
   again), after checking `er_Type` and `er_Product` at `$E80000`; then checks the image's `$1111` header and
   Kickstart sum, rewrites `ExecBase->ChkSum` for the cleared ColdCapture (the image keeps the warm path) and jumps
   to its reset PC; any mismatch restarts the Kickstart in ROM from the reset PC at `$F80004`. Coldstart's low-RAM
   clear stops at `RELAY_LO`, and its ChkSum check accepts a sum already right before counting a cleared coldstart
   vector back in. expansion.library's `exp_replay` rebuilds the recorded boards' ConfigDevs (those boards no longer
   answer at `$E80000`), takes their slots and runs the usual post-configuration (RAM, DiagArea); `exp_addram`
   leaves the image's 256 KB out of the board's memory (the part below and the part above are added). Limits: Zorro
   II autoconfig boards only (a Zorro III board makes the disk fall back to slow or chip RAM; a Zorro III board left pending
   after a reset is neither configured nor shut up and hides any board behind it), at most 8 boards; the
   relay area must survive a reset (a program that overwrites `$C00-$FFF` loses the reset path, as one that
   overwrites the image).
   Common path (every ROM): right after the vector fill, coldstart puts both CIAs back to their power-up state
   (ICR sources off, CRA/CRB stopped, flags read away, INTREQ PORTS/EXTER cleared): a 2.x/3.x host leaves CIA-A
   timer B running with its interrupt on, and the stale flag held INT2 once timer.device enabled bit 1, before
   cia_server is on the PORTS chain (issue #47). `kbd_selftest` waits at most 75 frames (beam counter) for the
   keyboard's power-up stream, which never comes after a soft-kick.
   `src/softkick/mkadf.py` writes the ADF: bootblock, image in blocks 2..513, relocation table in blocks 514..521,
   empty OFS volume "KickSlopStart" whose bitmap marks those blocks as used. The release workflow publishes the ADF
   with the ROM.
4. **hello-ROM** (`make hello`): single file via `vasmm68k_mot -Fbin` (M0 smoke test).
5. `src/rom/mkrom.py` pads to 256K, writes the footer + size field + checksum (`--base` = link address checked
   against the reset PC).
6. `romtool info` validates the container (`is_kick = ok`, `chk_sum = ok`) — hard gate of `make verify`.
7. `tests/boot_test.sh` boots the image under FS-UAE and asserts the **serial log** (primary channel, captured
   via a `socat` PTY bridge on `serial_port`): success marker present + failure marker absent;
   automatic fallback to the screen colour if there is no serial emission (e.g. hello-ROM). The ROM emits
   checkpoints (`chk core`/`chk mem`/`chk m24a|b|c` → `self-test passed`) locating any failure.

## Status

- **M0** (hello-ROM): delivered, verified (`is_kick` + green-screen boot).
- **M2.0→M2.3** (exec coldstart, `src/exec/`): delivered, verified (**white** screen boot = self-test passed).
  The reset enters at `$FC00D2`, switches to supervisor + freezes the hardware, **turns off the overlay** (chip RAM at
  `$0`), sets a stack below the jump table, builds **ExecBase** at `$7F000` (library node 34.2,
  `ChkBase=~base`, `MaxLocMem=$80000`, `AttnFlags=0`, `VBlankFrequency=50`, 9 system lists `NEWLIST`),
  builds the **V34 LVO jump table** (105 vectors, `lib_NegSize $276`, see `docs/exec-lvo-table.md`)
  with 13 LVOs implemented (Open/Close/Expunge, Forbid/Permit, Disable/Enable, AddHead/AddTail/Remove/
  FindName, AllocMem/FreeMem), initialises a **chip MemHeader** + MemList, publishes `SysBase` at `$4`,
  then **self-checks** and **self-tests** the functions through the jump table (dispatch + behaviour +
  coalescing). Phases traced in colour (red→blue→cyan→white; magenta = failure).
- **M2.4**: **multi-MemHeader** memory (selection by attribute, AvailMem, TypeOfMem);
  list primitives (Enqueue sorted by priority, Insert, RemHead, RemTail); non-blocking **tasks + signals**
  (TCB `ThisTask`, FindTask, AllocSignal/FreeSignal/SetSignal/Signal, SetTaskPri);
  non-blocking **ports/messages** (AddPort/RemPort/FindPort, PutMsg+Signal, FIFO GetMsg, ReplyMsg).
  ⚠️ "green" = structures handled correctly, NOT real scheduling. **Deferred to M3**
  (requires interrupts): blocking `Wait`/`WaitPort`, `AddTask`/`RemTask`, dispatch
  (`Switch`/`Dispatch`/`Cause`), waking a task on a signal.
- **M3a**: **interrupt plumbing**. 68000 level-3 autovector (`$6C`) → VBlank handler,
  `INTENA = VERTB|INTEN` ($C020), `SR=$2000` → the interrupt chain runs (VBlank counter that
  advances, proven over serial).
- **M3b**: **preemptive scheduler** (**supervisor** tasks). The VBlank handler is the preemption
  point: round-robin (saves the outgoing task's SP in `TC_SPREG`, Enqueue into `TaskReady`, RemHead
  the incoming one, restores its SP + GPRs, `RTE`). `AddTask` (-282) sets up the initial frame mirroring the dispatcher's
  pop. Proven by 2 demo tasks that **alternate** on serial (preemption) **while preserving
  their context** (register sentinels).
- **M3c** (mutual exclusion, prerequisite #1): `Forbid()` is now **honoured** by the scheduler.
  The VBlank handler defers the switch if a critical section is active — double guard `EB_TDNEST >= 0`
  (Forbid) **or** `EB_IDNEST >= 0` (Disable, closes the `addq`/`INTENA` window). These counters are
  **global** (ExecBase): legitimate because a forbidden task is never switched out, so `EB_TDNEST`
  always reflects the current task; since the switch does not touch these counters, no task is
  resumed with another one's count. **Defer-to-next-VBlank** model (no immediate yield on
  `Permit` in this milestone): the deferred switch is picked up at the next tick, never lost (`Permit`/`Enable`
  remain simple decrements/increments). exec critical sections wrapped in **Forbid/Permit** (task-vs-task
  exclusion; `Disable` is NOT used in this milestone — it would disturb `INTENA` during the
  pre-interrupt selftest) with a **single exit**: `AllocMem`/`FreeMem`/`AvailMem`/`TypeOfMem`
  (memory lists) + `AddPort`/`RemPort`/`PutMsg`/`GetMsg`/`ReplyMsg` (PortList + message queues).
  The raw list primitives and `FindName`/`FindPort` remain **unwrapped** (building blocks
  arbitrated by the caller, V34 exec contract; and the handler calls them -> wrapper = re-entry).
  Proven **deterministically** (shared counter observed across a forbidden window, independent of
  serial timing): `M3C LIVE` emitted iff Forbid honoured (A) AND no starvation (B). REDs verified:
  Forbid guard removed -> `FAILED`; `Permit` removed -> `EB_TDNEST` drift caught right at the
  Forbid/Permit assertion of the selftest.
- **M3d** (`Wait`/`WaitPort` + wake-on-signal): a task can now **block**.
  `Wait(sigset)` does a **SYNCHRONOUS switch** (voluntary): if no awaited signal is present,
  it pushes on ITS stack a frame that is an **exact mirror** of `vbl_handler`'s (`[d0-d7/a0-a6][SR][PC]`),
  puts the task in `TS_WAIT` in `TaskWait`, `RemHead`s the incoming one from `TaskReady` and switches — the
  two dispatch paths (preemptive + voluntary) share this format and `interrupts.s`. All the
  surgery is at **IPL 7** (atomic vs VBlank). `WaitPort(port)` loops `Wait(1<<MP_SIGBIT)` as long as
  the queue is empty; no lost wakeup (PutMsg does `AddTail` BEFORE `Signal`, and `Wait`'s recheck
  is atomic). `Signal` **wakes** a `TS_WAIT` task whose awaited bits arrive
  (`TaskWait` → `TaskReady`, `TS_READY`); the woken task runs at the **next scheduling point**
  ("defer" model, see yield-on-Permit below). Proven **deterministically** by a 2-port **request/reply
  ping-pong** (deadlock-free: exactly one task ready at each block):
  `M3D LIVE` emitted after `M3D_THRESH` round trips (repeated correct blocks+wakes); invariant
  `GetMsg != NULL` after `WaitPort`. REDs verified: wake-up disabled (`Signal`) → deadlock, marker
  absent; blocking disabled (`WaitPort` returns on an empty queue) → `GetMsg` NULL → `M3D FAILED`.
  Deliberate V34 assumption: `Wait` called outside `Forbid`/`Disable` (which it would break); return at IPL 0.
- **M3e** (immediate yield on `Permit`): a **higher-priority** woken task now runs **right at the
  `Permit`** that closes the waker's critical section, instead of waiting for the next tick. `Signal`,
  when it wakes a task with priority > the current one, sets `EB_ATTNRESCHED` (exec ABI `$12A`).
  `Permit`/`Enable`, on returning to the permitted state (`TDNest`/`IDNest` < 0, the other one not locked), if
  `AttnResched` is set, call `reschedule`: a **SYNCHRONOUS switch without blocking** that requeues the
  current task in `TaskReady` (round-robin by priority) and switches to the head (the higher-priority woken task).
  `reschedule` reuses the **common switch tail `dispatch_head`** (shared with `Wait`) and sets the
  same dispatcher-mirror frame; it works **independently of `SCHED_ON`** (direct switch, no
  IRQ). Proven in **COOPERATIVE** mode (`SCHED_ON=0`, no periodic preemption) to **isolate** the
  proof: task_L (pri 0, never blocks) `Forbid`/`Signal(task_H)`/`Permit`; task_H (pri 10) loops on
  `Wait`. The ONLY dispatcher of task_H is `Permit`'s `reschedule` → `M3E LIVE` emitted after 500 yields
  ⟺ yield-on-Permit correct. RED: yield disabled in `Permit` → task_H starves (marker absent).
- **M3f** (recombination of yield + preemption): periodic preemption (`SCHED_ON=1`) and
  yield-on-`Permit` **coexist without context corruption**. The three switch paths are
  unified: `dispatch_head` (RemHead + switch + `rte`, common to all three) and `requeue_and_dispatch`
  (round-robin requeue of the outgoing task + `clr AttnResched` + `dispatch_head`, shared by the handler and
  `reschedule`). The handler **clears `AttnResched` on every switch** (a tick satisfies a pending yield
  request → no redundant `reschedule` at the next `Permit`); `reschedule` re-tests
  `AttnResched` at IPL 7 (idempotent, closes the read-at-IPL0/call race). Proven by 3 tasks
  (`SCHED_ON=1`): task_H (pri 10, yield target), task_L (pri 0, signals+yields), task_S (pri 0,
  pure spinner dispatched ONLY by preemption). Context sentinel (d7) checked after
  every switch in all three tasks → `M3F FAILED` if corrupted. `M3F LIVE` emitted when `WP_CONS`≥100
  (repeated yield) AND `WP_SPIN`≥5 (task_S ran via preemption). **Preemption confirmed load-bearing**
  by the RED (`SCHED_ON=0` → task_S monopolises → task_L no longer signals task_H → `WP_CONS` freezes →
  marker absent). Scope of the proof: M3f validates the **mechanics** of the yield and the coexistence without
  corruption; the **necessity** of the yield remains proven by M3e (cooperative demo, commit 18cba43), because
  under `SCHED_ON=1` a tick would dispatch task_H anyway (proof not isolable in a single mode).
  The anti-race code (handler clears a set `AttnResched`, `.rs_none` branch) is correct by
  inspection but **inert** in this demo (task_L signals under Forbid → the tick defers).
- **M4** (resident scan + InitResident): the **data-driven discovery machinery** of the modules.
  `build_reslist` (`resident.s`) scans `[RESSCAN_LO,RESSCAN_HI)` (the whole ROM) for ROMTags —
  `RTC_MATCHWORD` word ($4AFC) at an even address whose `RT_MATCHTAG` points to itself (rejects a
  stray `$4AFC`, e.g. the immediate of the scan's own `cmp.w`) — resumes at `RT_ENDSKIP`, builds the
  NUL-terminated array `ExecBase->ResModules` sorted by **decreasing** `RT_PRI` (stable bubble sort).
  `InitCode` walks it and calls `InitResident` on each module (version filter). `InitResident`
  validates the matchword then, for direct-init (RTF_AUTOINIT clear), jumps to `RT_INIT` with the
  ABI convention **`D0=0, A0=segList, A6=ExecBase`** (the resident is not passed); **AUTOINIT (MakeLibrary +
  InitStruct) is DEFERRED** (no-op). `FindResident` searches by name in `ResModules`. Proven by 3
  demo residents (pri 60/10/-20) **placed in memory in a different order** (mid, lo, hi) so that
  the sort is load-bearing: names emitted `hi→mid→lo` (priority order), `RES_COUNT==3`, FindResident
  finds the right one. RED: sort disabled → init in scan order → order check fails; `InitResident`
  dispatch disabled → `RES_COUNT=0`. ⚠️ **This is NOT yet the boot handoff**: the M4 phase
  runs then the hard-coded M3f demo executes (real launching by a resident will come with the
  real modules). Direct-init convention **checked** against the exec AutoDoc (corrected along the way).
- **M5a** (AUTOINIT: `MakeLibrary` + `MakeFunctions` + `InitStruct`): the AUTOINIT path of
  `InitResident`. `MakeLibrary(vectors, structure, init, dataSize, segList)` allocates negSize (jump table)
  + dataSize (`MEMF_CLEAR`), base = alloc+negSize, builds the jump table via `MakeFunctions` (vectors
  **absolute** longword OR **relative** word if the 1st word = -1, terminated by -1), sets
  `LIB_NEGSIZE`/`LIB_POSSIZE`, `InitStruct`s the data table then calls the init function (**D0=base,
  A0=segList, A6=ExecBase**). `InitStruct` interprets the `ddssnnnn` stream (INITBYTE/WORD/LONG path:
  dd=11 24-bit offset, ss size, single item, + word re-alignment + 00 terminator). `InitResident`
  AUTOINIT: `MakeLibrary` then Enqueue of the base in the list according to `RT_TYPE`, **without** filling
  name/type/version (V34 quirk — the module does it). Direct-init calling convention (D0=0/A0=segList)
  vs MakeLibrary init (D0=base/A0=segList): **checked against the AutoDoc** (distinct). Proven by
  a demo AUTOINIT resident (`demo.autolib`, relative vector table): jump table built (func0 returns
  $5A via `jsr -6(base)`, the order of the vectors is load-bearing), `InitStruct` sets version+type, init
  func sets revision+name, lib found in `LibList`. RED: `InitStruct` disabled → version wrong; init
  func call removed → name wrong.
- **M5b** (`cia.resource` — 1st real resident module): ROMTag `cia.resource` (direct-init, pri 80)
  scanned by `build_reslist`; `cia_init` creates `ciaa.resource` + `ciab.resource` via `MakeLibrary`
  (library-like base + jump table `AddICRVector`/`RemICRVector`/`AbleICR`/`SetICR`), names them, sets the
  CIA hardware base (`$BFE001`/`$BFD000`), `AddResource`. Exec exposes `AddResource` (-486, Enqueue
  `ResourceList`) and `OpenResource` (-498, `FindName`). The functions manage the 5 ICR vector slots
  + the ICR mask shadow + the chip's ICR register (`AbleICR` bit7=enable). Proven: `OpenResource`
  ("ciab.resource") finds the base, correct hardware base, `AbleICR($81)` sets bit0 of the shadow,
  `AddICRVector` registers (returns NULL, free slot). RED: `AddResource` broken → not found; `AbleICR`
  broken → shadow wrong. ⚠️ **DEFERRED**: the **INT2/INT6 dispatch** (the registered vectors do not
  fire — Paula INTENA PORTS/EXTER + autovectors `$68`/`$78` not set → inert and safe).
  `SetICR` is a stub (interrupt status deferred). CIA vector table **absolute** (the demo
  M5a AUTOINIT demo being relative, both branches of `MakeFunctions` remain exercised).
- **M5c** (`timer.device` — 2nd real resident, 1st device): ROMTag `timer.device` **AUTOINIT** (pri 50)
  scanned then created by the AUTOINIT path of `InitResident` (`MakeLibrary` + Enqueue into `DeviceList` by
  `RT_TYPE`=NT_DEVICE). Its data table (`InitStruct`) sets `LN_TYPE`=NT_DEVICE + `LIB_VERSION`; its init
  func sets `LN_NAME`="timer.device" (V34 quirk: `InitResident` does not fill the fields). Standard
  device vectors (Open/Close/Expunge/ExtFunc/BeginIO/AbortIO), stubs. Proven: `FindName(DeviceList,
  "timer.device")` finds the base, `LIB_VERSION`/`LN_TYPE` (InitStruct), `Open` via `jsr -6(base)`
  increments `LIB_OPENCNT`. RED: name not set → not found; `Open` broken → count wrong. ⚠️ **SCOPE**:
  device **created + named + listed + jump table (Open)**. **DEFERRED**: units (VBLANK/MICROHZ/ECLOCK),
  request queue, functional `BeginIO` (stub). The scan thus produces the OS by instantiating REAL
  resident modules — but neither `cia.resource` nor `timer.device` does any functional work yet
  (named/listed skeletons). The **demo** residents (`demo.res.*` + `demo.autolib`) are **kept**
  in the scan as M4/M5a non-regression coverage (they interleave by priority and strengthen
  the proof of the sort) — to be removed when the real modules cover these proofs.
- **M6a** (**functional** VBLANK unit of `timer.device`, without CIA): **first observable OS
  behaviour** produced by the resident machinery + interrupt + messages. `BeginIO(TR_ADDREQUEST)`
  converts the timeval into ticks (`secs*50 + micro/20000` for the VBLANK unit; M7l separates the conversion of
  the MICROHZ unit into real µs, see the M7l bullet), stores the countdown in `TR_TIME`, enqueues
  the request on the VBLANK unit's queue (under `Disable` — queue shared with the handler). The VBlank
  handler calls `timer_vblank_service` every tick (originally the `VBL_SVC` hook; **M7f**: became a
  server of the VERTB chain); the service decrements each request and, at 0, removes it and **replies** to it.
  KEY POINT (originally M6a): the reply in interrupt context could NOT use `PutMsg`/
  `ReplyMsg` because they called `Permit` -> `reschedule` **synchronously in the middle of the interrupt**;
  M6a therefore used a bespoke routine (`timer_reply`) that only set `AttnResched`. **M7d** made
  `PutMsg`/`ReplyMsg` interrupt-safe (Disable/`raw_enable`, without yield) and **M7i** removed `timer_reply`
  in favour of direct `ReplyMsg` (see the M7i bullet). Proven (M6a): a request of
  100000 µs (= 5 ticks) is replied to after ~5 VBlanks (measured delay ∈ [3..40]) **and** `exec_Signal`
  from the handler does set the bit (checked in the boot task's `TC_SIGRECVD`). RED: hook cut →
  timeout; reply removed → timeout. **SCOPE**: proven = timer+interrupt+messages+`exec_Signal`
  from the IRQ; **NOT yet shown** = a task that **blocks** on a timer and is woken
  (`Wait`→timer-wake) — requires a real waiting task (the boot task is `TS_RUN`, no-wake branch).
- **M6b** (CIA interrupt dispatch, INT2/CIA-A): the ICR vectors registered in `cia.resource`
  now **fire**. `init_ints` installs the 68000 autovectors `$68` (INT2/CIA-A) and `$78`
  (INT6/CIA-B) and enables Paula INTENA PORTS (not EXTER — see below). `int2_handler` raises IPL 7,
  reads the chip's ICR register **only once** (ACK + clears all pending bits), then `cia_dispatch`
  calls the vector of each set bit (`a1`=IS_DATA, `a5`=IS_CODE, `a6`=SysBase), and acknowledges Paula.
  Same mid-handler discipline as M6a (a vector that `Signal`s does not reschedule inside the IRQ; loop
  state in d2/d3/a2, which the server convention preserves). Proven **end to end**: `AddICRVector`
  (timer A, bit 0) + start of CIA-A Timer A one-shot → underflow → /IRQ CIA-A → INT2 → autovector →
  `cia_dispatch` → the test vector increments a counter (detected by the boot). RED: vector call
  cut → timeout; **chip ICR enable cut → timeout** (this RED proves the whole chain, because it can
  only pass if the emulated CIA really drives the interrupt). Cleanup after the proof (RemICRVector +
  timer stop + PORTS disabled).
  ⚠️ **Gate (M6b → requalified by M7a)**: M6b ran in a **cooperative** context (`SCHED_ON=0`) +
  CIA disabled before M3f, because an active CIA source of level > 3 under preemption posed a hazard
  (see M7a for its exact nature, which was not the one originally written here). `int6_handler`/EXTER
  (CIA-B) remained wired but not enabled. **M7a lifts this blocker for list re-entrancy.**
- **M7a** (list re-entrancy gate + MICROHZ unit via CIA-B/INT6 + task blocking on a timer):
  **the real hazard was not the stack** (in the supervisor-tasks-same-stack model, the interrupt
  frames unstack correctly; stack corruption through a shared SSP remains **latent**
  until user mode = M7c). The real hazard = **re-entrancy of the scheduler lists**: `vbl_handler`
  did its TaskReady `Enqueue`/`RemHead` at **IPL3**, so INT6/CIA-B (level 6 > 3) could
  preempt it right in the middle, and the `exec_Signal` of the MICROHZ wake-up also did `Enqueue(TaskReady)` on
  the same half-updated list → corruption. **Fix 1**: `requeue_and_dispatch` raises IPL7 around
  the critical section only (not the whole `vbl_handler` — INT6 must preempt the VBlank elsewhere);
  `exec_Wait`/`reschedule` already entered it at IPL7. **Fix 2**: `timer_reply` does its `AddTail`
  (reply-port msglist, shareable between the VBLANK and MICROHZ units) at IPL7. The **MICROHZ unit**
  (2nd queue `TIMER_MICROQ`, decremented by `timer_micro_service` registered as the ICR vector of CIA-B's
  timer A) wakes a **blocked task** (`task_timer`: `BeginIO`→`Wait`→wake by the IRQ). **Structural**
  proof via `VBL_INSURG`/`VBL_CLASH`: at IPL7 INT6 is masked during the surgery →
  `VBL_CLASH==0` is **guaranteed** (not probabilistic). GREEN "M7A TIMER OK" (wake-ups + `VBL_CLASH==0` +
  5 s time gate). RED#1 (gate removed, IPL3) → clash < 1 s → "M7A FAILED". RED#2 (wake-up broken) →
  `task_timer` frozen, "M3F LIVE" still present → isolates the wake-up path. Yield re-proven in
  **cooperative** mode (`SCHED_ON=0`, `task_S` removed → `task_timer` woken by the yield alone): my change
  to the shared tails did not regress the reschedule. `int6_handler`/EXTER now **enabled and tested**.
  MICROHZ in M7a = "1 tick = 1 CIA-B IRQ" (IRQ/wake-up path proven; **real µs calibration delivered in M7l**).
- **M7b** (interrupt dispatcher BY NUMBER): table `IntVects[16]` (AllocMem'd, pointer in
  `EB_INTVECTS`) + `SetIntVector` (exclusive vector: copies IS_DATA/IS_CODE) + `AddIntServer` (server
  chain sorted by `LN_PRI`, walked by `intr_chain_walker`; Z clear on return = "handled, stop", Z set =
  continue, see AutoDoc). The hardcoded autovectors `int2_handler`/`int6_handler` are replaced by
  **generic** `int2_dispatch` ($68/PORTS) / `int6_dispatch` ($78/EXTER) that dispatch via `IntVects`.
  cia.resource is re-expressed as SERVERS: `ciaa_server` (PORTS, via `AddIntServer`) and `ciab_server`
  (EXTER, via `SetIntVector`) — i.e. cia.resource IS the PORTS/EXTER handler, as in the real exec.
  CAVEAT: dispatch by NUMBER + chain, NOT PER-LEVEL IPL fidelity (the handlers stay at IPL7 on
  entry, M7a gate discipline); VERTB keeps a dedicated `vbl_handler` (VERTB→chain refactor + switch-on-
  IRQ-exit deferred). PROOF: GREEN "M7B PORTS OK" (chain [ciaa_server pri 10, srv2 pri 0], the 2
  called in order) + "M7A TIMER OK" now via `SetIntVector`/EXTER + "M3F LIVE". RED: 2nd
  server not added → M7B FAILED; EXTER vector removed → M7A absent; M7a gate (IPL7 removed) re-proven
  through the new EXTER path → `VBL_CLASH>0` → M7A FAILED. Two bugs caught during bringup:
  (1) vasm truncates an EQU operand at the space -> `INTVECTS_TOTAL` underestimated (128 instead of 352) ->
  under-allocation; (2) `move.l (an),Ax` = MOVEA which does NOT AFFECT the CCs -> `beq` on stale flags ->
  read `node->Succ` into a DATA register first.
- **M7c** (USER-MODE tasks on a shared SSP + DEFERRED switch): tasks run in user mode
  (SR bit S=0), each on **its own user stack**; interrupts + kernel on **ONE shared supervisor stack**
  (STACKTOP region). Derived from the public "The Exec Microkernel" spec (AROS) + 68000 mechanics, zero
  transcribed code. Common prologue (IPL7 + `movem` → frame `[GPR][SR][PC]` 66 bytes on the SSP); the `intr_exit` epilogue
  dispatches ONLY at the **user boundary** (S bit of the saved SR == 0 = a user task was interrupted,
  not a nested IRQ — this is the nest count, read from the S bit). `dispatch` **relocates** the SSP frame→user
  stack of the outgoing task (`TC_SPREG` now points into a user stack), saves/restores the PER-TASK nesting
  (`TC_IDNESTCNT`/`TC_TDNESTCNT`↔`EB_*`) and synchronises INTENA → the SSP is NEVER shared between task
  contexts (hazard neutralised). VOLUNTARY switch (Wait/reschedule) via `trap #0`/`#1`. `AddTask` sets SR=$0000
  + nesting=-1. `exec_Signal`/`exec_Wait`/`timer_reply` move from SR atomicity to a **bare critical section**
  (Disable INTENA + `raw_enable`, user-safe, callable from an IRQ without scheduler re-entrancy). Launching
  the 1st task = supervisor→user transition. **Deferred dispatch flag** (exec spec): an IRQ server that
  wakes a higher-priority task (AttnResched set by Signal) causes the switch at interrupt EXIT,
  without waiting for a Permit or the VBlank — otherwise the wake-up depends on phase luck (resonance). PROOF: GREEN
  "M7C USERMODE OK" (user mode proven by `move sr` → S bit==0, + N preemptions survived) with M3F/M7A/M7B
  still GREEN on the new model (7/7 runs, `VBL_CLASH==0`, d7 sentinels intact). RED: tasks in
  supervisor ($2000) → hang; relocation bypassed (inline sp-swap on the shared SSP) → crash; prologue IPL7
  removed → crash. Cooperative (SCHED_ON=0, task_s removed) re-proven: M3F LIVE via the yield alone + M7A.
- **M7d** (INTERRUPT-SAFE ports): `PutMsg`/`GetMsg`/`ReplyMsg` manipulate `MP_MSGLIST`, which can be touched
  from an INTERRUPT (IRQ-driven device). Forbid (TDNest) does NOT mask interrupts -> an IRQ
  that `PutMsg`/`ReplyMsg`s can interleave with a task's `GetMsg` on the same doubly linked list
  (RemHead vs AddTail) -> corruption. FIX: BARE critical section (Disable INTENA + `raw_enable`, without the reschedule
  tail -> no scheduler re-entrancy from the IRQ), which ALSO masks interrupts. AddPort/
  RemPort stay Forbid (PortList not touched by IRQs). ReplyMsg->PutMsg->Signal nesting: only the outermost
  `raw_enable` turns INTEN back on. PROOF: serial "M7D PORTS OK" — a shared port (K=4 messages, MAGIC +
  IN_HAND + lost-node detector) hammered by task_port (TASK) AND timer_micro_service (INTERRUPT,
  GetMsg+PutMsg on each INT6) coexisting with M3F/M7A/M7C (4/4 runs, zero corruption). RED (A/B under dedicated
  MAX CONTENTION — task_port high pri, no rate limit, 90 s window): ports in Forbid -> "M7D FAILED:
  shared-port list corrupted"; SAME contention, ports in Disable -> clean. The race is statistical
  (sub-µs RemHead/AddTail window, CUMULATIVE corruption on a doubly linked list): deterministic under
  max contention + long window, not triggered by the lightened coexistence demo.
- **M7e** (PER-LEVEL IPL fidelity): handlers no longer raise IPL7 in the prologue — they run at their **native**
  IPL (VBlank=3, PORTS=2, EXTER=6, set by the CPU when taking the autovector). Consequence: a higher-level
  source preempts the **body** of a lower handler (INT6 preempts the body of `vbl_handler`). The
  switch's critical section (`dispatch`: relocation then TaskReady Enqueue/RemHead) is masked by a **brief
  IPL7** (`move #imm,sr`), NOT by INTENA-off. **Empirical discovery (FS-UAE)**: masking with INTENA-off leaves
  a race — the INTENA write has a **propagation delay** (Amiga quirk), so an INT6 already asserted on the
  IPL lines overlaps the surgery window. The SR (IPL) write, on the other hand, is **internal to the CPU = instantaneous**.
  **Privilege argument** (why IPL here but INTENA elsewhere): the surgery runs in SUPERVISOR mode (reached
  via `intr_exit`/trap) → `move to SR` legal → IPL7 possible. `Signal`/`PutMsg`/`GetMsg`/`Wait`/`timer_reply` are
  callable from a USER-MODE task where `move to SR` is **privileged** (68000 manual) → they cannot raise
  the IPL → they keep INTENA-Disable. **Honesty (M7d consistency)**: the write-delay window therefore affects EVERY
  INTENA-masked section callable in user mode — Signal, the M7d ports, Wait, timer_reply — by necessity; it is
  tolerated by the re-check (Wait re-tests on wake-up) and empirically benign for the M7d ports even under max
  contention. ONLY the supervisor-side switch was promoted to IPL. The frame relocation (SSP→user stack) stays at the native
  IPL without a mask: INT6 nests BELOW `sp`, the outgoing frame `[sp,sp+66)` is intact. PROOF: serial
  "M7E IPL OK" gated on `VBL_PREEMPT_COUNT>0` (INT6 preempts the vbl body, `timer_micro_service` detector) AND
  `VBL_CLASH==0` (zero INT6/surgery overlap — `VBL_CLASH` is an OVERLAP proxy, a precondition of corruption,
  NOT a corruption detector). GREEN 3/3; RED1 (`M7E_SURGERY_INTENA=1`, surgery with INTENA-off) → `VBL_CLASH>0`
  "M7A FAILED" 3/3 (proves IPL7 load-bearing); RED2 (`M7E_PROLOGUE_IPL7=1`, IPL7 in the prologue) → `M7E IPL OK`
  absent 2/2 without crash (proves the native IPL load-bearing, not cosmetic); cooperative non-regression
  (`M7E_COOP=1`, `SCHED_ON=0`, yield-only) re-proven. The dispatcher idle (reached only if TaskReady is empty
  after a Wait) is not exercised by these demos (the round-robin/spin tasks keep TaskReady populated) — documented.
- **M7f** (VERTB AS A SERVER CHAIN): the dedicated VBlank handler `vbl_handler` is replaced by
  `int3_dispatch`, a generic dispatcher mirroring `int2_dispatch`/`int6_dispatch` -> `intr_dispatch_number`
  `(INTB_VERTB=5)` -> **server chain by priority**. Model now UNIFORM for the 3 autovectors
  in use: PORTS(int2)/VERTB(int3)/EXTER(int6). The **scheduling decision** (round-robin quantum) becomes
  `sched_server`, a pri 20 VERTB server that sets `EB_ATTNRESCHED` (under the same guards as the old
  `vbl_handler`: `SCHED_ON && !Forbid && !Disable && TaskReady` non-empty -> the round-robin RESPECTS Forbid);
  `intr_isr_defer` consumes it at IRQ exit (like an INT6 wake-up). Faithful: the real exec has a VBlank
  server that sets the AttnResched flag. `timer.device` registers its VBLANK service via `AddIntServer(VERTB,
  timer_vblank_int)` (pri 0) instead of the `VBL_SVC` hook (removed); `timer_vblank_service` returns Z set
  ("continue the chain"). **Key risk handled**: `intr_chain_walker` re-supplies `a6` BEFORE each server
  but does NOT restore it after the last one (the servers only preserve d2-d7/a2-a4) -> `intr_isr_defer`
  **reloads `a6=SysBase`** before reading `EB_ATTNRESCHED` (otherwise dispatch decisions on a clobbered a6). The
  Interrupt structs live in reserved low RAM (< `HEAP_LOWER`, outside the AllocMem pool; AddIntServer Enqueues them).
  PROOF: serial "M7F VERTB OK" gated on `VERTB_CHAIN_N` (counter of the TAIL server `vbl_tail`, pri -10)
  -> proves that the walker goes through the WHOLE chain (sched(20) + timer(0) before tail(-10), in priority order);
  the scheduler (M3F LIVE) AND the timer (M7A/M6A via `timer_vblank`) work THROUGH the chain. GREEN
  3/3 (0 FAILED); RED (`M7F_SCHED_STOPS_CHAIN=1`, sched returns Z clear) -> the walker STOPS the chain
  after sched -> `timer_vblank`/`vbl_tail` never called -> "M6A FAILED: timer VBLANK unit incorrect"
  2/2 (proof: the call-all Z-set semantics = the walk DOES dispatch the following servers in sequence).
  Non-regression of M3f + cooperative (`M7E_COOP=1`) + M7e ("M7E IPL OK") + M7a/M7c/M7d re-proven in the same
  boot. **Discovery (initial RED hypothesis invalidated empirically)**: removing the VBlank quantum ALONE
  (`sched_server`) does NOT stop preemption -> "M3F LIVE" is emitted anyway, because INT6 (MICROHZ ~140/s)
  co-drives the round-robin: ANY deferred dispatch (`intr_isr_defer`, d6=1) requeues the outgoing task and rotates the
  equal-priority tasks. The VBlank quantum is therefore redundant with a fast INT6 timer in this demo; it
  remains the right (faithful) place for the decision, but its effect cannot be isolated here. OUT OF SCOPE
  (M7g+): INT3 remains single-source VERTB (no COPER/BLIT INTREQR decoding).
- **M7g** (MULTI-SOURCE INTREQR DECODING): `int3_dispatch` no longer assumes VERTB alone — it reads
  `INTREQR & INTENAR` and dispatches+acks EACH pending level-3 source (COPER bit4 / VERTB bit5 /
  BLIT bit6) via `IntVects[n]`. VERTB -> M3a counter + chain (M7f); COPER/BLIT -> their vector. `int2`
  (PORTS) / `int6` (EXTER) remain single-source: their level has only ONE Paula source (correct optimisation,
  not a generic loop). The mask of pending sources is held in `d2`, preserved across the
  dispatches by the server convention (walker `movem d2/a2-a4`; `coper_test` only touches its counter);
  `a6` is reloaded after each dispatch (M7f lesson). **Correctness bonus**: on a SPURIOUS INT3 (ack
  propagation delay, see M7e) the 3 `btst`s fail -> no dispatch, vs M7f's unconditional VERTB
  dispatch. PROOF: a 2nd level-3 source (COPER) is TRIGGERED BY SOFTWARE (`INTREQ=SETCLR|COPER`
  from the VERTB server `vbl_tail`, rate-limited 1/4; no graphics required); `IntVects[COPER]` =
  `coper_test` (exclusive vector) increments `COPER_FIRED`. Serial "M7G MULTISRC OK" gated on
  `COPER_FIRED>=seuil` -> int3 serves EACH pending level-3 source (COPER on its own INT3, VERTB
  on its own), not only VERTB any more. **Exact scope**: SEQUENTIAL per-source is proven (vbl_tail sets
  COPER DURING the VERTB INT3 -> d2 is already sampled -> COPER served at the NEXT INT3); the
  co-pending case (VERTB+COPER on the SAME INT3) is NOT isolated. BLIT: path present but by inspection
  only (no BLIT source in the demo; identical to the proven COPER path). GREEN 3/3 (0 FAILED);
  RED (`M7G_MONO_SOURCE=1`) -> int3 decodes+acks COPER but does NOT dispatch it -> "M7G" absent,
  `COPER_FIRED` frozen, everything else identical WITHOUT a storm (proof: dispatch by decoded source is
  load-bearing). Note: a real single-source (ack VERTB only) WOULD LIVELOCK the machine (level-3 COPER
  pending-not-acked -> INT3 in a loop); hence the "dispatch-skip" RED, which cleanly isolates the variable.
  Non-regression of M3f + cooperative + M7a..M7f re-proven in the same boot.
- **M7h** (REAL QUANTUM): `sched_server` no longer sets `AttnResched` on EVERY tick — it counts
  `QUANTUM_ELAPSED` and only preempts after `M7H_QUANTUM` time-slice ticks (default 4, like
  exec's SysBase.Quantum). `dispatch_in` resets `QUANTUM_ELAPSED` on a REAL task change
  (incoming != outgoing; no reset on dispatch-to-self). Strict priority was ALREADY correct
  (RemHead picks the highest pri, Enqueue requeues by pri, Signal preempts on a higher-priority wake-up) ->
  no priority gap, M7h = quantum only. **Observability (direct consequence of M7f)**: in the NORMAL
  demo, INT6 (task_timer ~140/s) dispatches -> `dispatch_in` resets `QUANTUM_ELAPSED` before it
  reaches the quantum -> the quantum ALMOST NEVER fires (QUANTUM_EXPIRE_N≈0); it is a
  quasi no-op and the rotation stays driven by INT6 (non-regression M3F..M7G OK). The quantum is only
  OBSERVABLE in ISOLATION (`M7H_QUANTUM_DEMO=1`): `setup_demo_tasks` creates only task_s + task_q2
  (2 spinners pri 0, no higher-priority preempter nor yield; INT6 runs but Signals nobody ->
  does not rotate) -> the VBlank quantum becomes the ONLY rotator. PROOF: "M7H QUANTUM OK" gated on
  `QUANTUM_EXPIRE_N*2 < VBL_COUNT` (rate ≈ VBL/4 for QUANTUM=4 -> quantum > ~2 ticks) AND `WP_SPIN>0`
  (task_s ran = real rotation, not monopolised). GREEN-default 3/3 (non-reg, M7H absent);
  GREEN-isolation 2/2 ("M7H QUANTUM OK"); RED-isolation `M7H_QUANTUM=1` -> rotation every tick ->
  `QUANTUM_EXPIRE_N≈VBL_COUNT` -> discriminant fails -> "M7H" absent 2/2; cooperative OK. Honest
  framing: FAITHFUL quantum, observable only in isolation; quasi no-op by default = correct consequence of
  the architecture (INT6 co-drives), not a weakness.
- **M7i** (`timer_reply` -> `ReplyMsg`): the bespoke reply routine `timer_reply` (M7c) is REMOVED.
  It existed because at the time `PutMsg`/`ReplyMsg` called `Permit` -> a SYNCHRONOUS reschedule
  forbidden in the middle of an interrupt. M7d made these primitives interrupt-safe (Disable INTENA +
  `raw_enable`, WITHOUT the Permit/yield tail) -> the hack no longer has a reason to exist. The 2 services that
  replied (timer_vblank_service / timer_micro_service, interrupt path) now call
  `LVO_REPLYMSG` directly (AddTail + Signal + NT_REPLYMSG mark, atomic, no yield in IRQ).
  `timer_beginio` was NOT a caller (it forces min 1 tick -> deferred reply, and runs in task
  context). Register-safe: ReplyMsg clobbers d0/d1/a0/a1, preserves d2-d7/a2-a6 (the loop invariants
  d2/a2/a4, and d3/a5 for the micro path, survive). PROOF = EQUIVALENCE: set of markers
  IDENTICAL to the M7h default demo (M3F/M6A/M7A/M7C/M7D/M7E/M7F/M7G, 0 FAILED) on GREEN 3/3 +
  cooperative — the swap is observably inert (refactor, not a new mechanism; no RED apart from a
  planted bug). The inverted justification ("we do NOT use ReplyMsg because Permit yields") was corrected
  everywhere (timer.s header, service comments, this document).
- **M7j** (`RemTask` — LIFE CYCLE): `RemTask(task a1)` removes a task and frees its stack
  (`TC_SPLOWER..TC_SPUPPER`) + its TCB (`TC_SIZE`). Two paths. **SELF** (`a1`=0 or ThisTask — the case
  "a task ends": its body RTSes -> `task_exit` -> `RemTask(self)`): `trap #2` -> supervisor.
  Implementation of the advisor's option (D): once in supervisor we run on the **shared SSP**, so
  the outgoing task's user stack is NO LONGER used and can be freed; we `FreeMem` the stack then the TCB, then we
  switch to the next task exactly like launching the 1st task (`RemHead` + `dispatch_in`,
  DOES NOT RETURN). **Traps handled**: (1) `FreeMem` uses Forbid/Permit and Permit YIELDS -> we wrap
  the teardown in an OUTER `Forbid` (the inner Permit sees TDNEST>=0 -> no yield) + IPL7 (masks
  IRQs); (2) we clear `EB_THISTASK` BEFORE `FreeMem(TCB)` because `dispatch_in` reads it (cmp QUANTUM_ELAPSED M7h)
  -> no read of a freed TCB; (3) QUANTUM_ELAPSED is global -> `dispatch_in` resets it on the switch
  (M7h note closed). **NON-SELF** (`a1` != ThisTask, ready/waiting task): no trap nor switch — Forbid
  (anti-yield) + Disable (vs IRQ) + `Remove` + `FreeMem` stack+TCB + raw_enable + Permit, return to the caller.
  PROOF: "M7J REMTASK OK" — task_rm (pri 0) runs `RM_THRESH` times then RTSes -> `task_exit` ->
  `RemTask(self)`; task_timer (survivor) captures `AvailMem` BEFORE creating task_rm, then confirms
  that after the self-removal `AvailMem` has risen by at least `M7J_RECOVER` (stack 2048 + TCB) = successful free.
  GREEN 2/2 + default non-regression (M3F..M7G, 0 FAILED, M7J absent because task_rm is outside the default config) 3/3
  + cooperative; RED (`M7J_NOFREE=1`, FreeMem skipped) -> `AvailMem` does not rise -> "M7J" absent 2/2,
  WITHOUT crash (task_rm properly removed from scheduling, only the memory leaks). **Limits**: non-self by
  inspection (the demo exercises self); `tc_MemEntry` not freed (no demo task allocates one) -> out of scope.
  **Fixed in step 10** (see "Faithful memory releases"): RemTask now frees only `tc_MemEntry`, like the
  real exec; stack and structure are described in it by `task_alloc`.
- **M7l** (REAL µs MICROHZ CALIBRATION): before M7l, `timer_beginio` converted `TV_MICRO` into ticks via
  `/20000` (the 50 Hz VBLANK factor) for BOTH units -> on the MICROHZ unit (CIA-B, latch `$00FF` = 255
  E-clock ticks) `TV_MICRO` was NOT worth real µs (a "400000 µs" request lasted ~7 ms, not 400 ms).
  M7l SEPARATES the conversion per unit: MICROHZ counts in CIA-B interrupts via `US_PER_INT`=359 /
  `INTS_PER_SEC`=2782 (PAL E-clock 709379 Hz = CPU/10, latch 255 -> ~359.5 µs/int); VBLANK keeps `/20000`.
  `TV_MICRO` therefore means real µs, at the resolution of one interrupt (~360 µs). (Replaced in step 10:
  one-shot armed on the deadline, stays in E ticks — see "STEP 10 — PERFORMANCE".) PROOF = CROSS-CLOCK
  (NOT tautological: CPU E-clock vs display raster, different hardware): a 0.5 s MICROHZ request must
  elapse in ~25 VBLANK ticks (independent 50 Hz clock). GREEN "M7L MICROHZ CALIB OK" = elapsed ∈ band
  [22,28] (3/3). RED (`M7L_OLD_CONV=1`, VBLANK conversion restored on MICROHZ): the 0.5 s request expires in
  ~25 interrupts ≈ 9 ms < 1 VBLANK tick -> elapsed ~0-1 -> M7L ABSENT, M3F..M7G green (2/2, surgical RED:
  the request value of the `task_timer` loop is gated in parallel via `TT_MICRO_REQ` to keep the PERIOD
  ~7 ms under both conversions). COOP: non-regression of all earlier markers (M3F/M6A/M7A/M7E/M7F/
  M7G, 0 FAILED); M7L is a proof of the DEFAULT build (just as M7C/M7D depend on the spinners, M7H on
  isolation): in cooperative mode the wake-up latency (task_timer pri 10 does not preempt task_h pri 10 — Signal at
  equal pri does not set AttnResched -> waits for task_h's yield) inflates the measured VBLANK window beyond the
  tight band -> M7L not emitted. This is a MEASUREMENT artefact, not a calibration error — PROVEN BY CONSTRUCTION:
  the countdown is 1392 CIA-B interrupts on the hardware timer (latch `$00FF`, not gated, identical in EVERY
  build) so completion is fixed at ~0.5 s ≈ 25 ticks whatever `SCHED_ON` is; hence `elapsed = 25 + head(<1) +
  wake-up-latency`, and only the wake-up latency differs between preemptive and cooperative (immaterial magnitude, deductive
  mechanism; also confirmed empirically: band widened to [22,250] -> M7L reappears in coop). **Limits**: sub-interrupt
  resolution (< 360 µs, live read of the E latch) + ECLOCK unit deferred; the `secs` path of the conversion
  is not exercised by the demos (both requests have secs=0) -> correct by construction, not proven empirically.
- **M4 graphics DONE** (Copper → bitplane → resident graphics.library → display generated by the ABI). **M5 intuition: resident skeleton + `ViewAddress` DONE** (`src/intuition/`); the "insert Workbench disk" screen is postponed to **M6** (its real trigger = no bootable volume; the public docs confirm it is NOT an intuition function — refuse the synthetic screen, see the M7k-postponed logic).
- **exec `OpenLibrary` DONE** (`library.s`: `OpenLibrary`/`CloseLibrary`/`OldOpenLibrary`; serial marker M5O: success version 34 + OpenCnt+1, version gate 99→0, non-existent lib→0, CloseLibrary→OpenCnt-1; RED `OPENLIB_NO_VERCHECK`). The M4c1/M5 proofs (FindName+Open by hand) can now be refactored to go through `OpenLibrary` (follow-up).
- **dos.library resident skeleton DONE** (`src/dos/`: `DosBase`+`RootNode`+`DosInfo` linked by **BPTR**, structures separately AllocMem'd/long-aligned; `DateStamp`-192 → (0,0,0) clock not set + returns the pointer; serial marker **M6D**: AUTOINIT→LibList + BPTR round-trip `rn_Info<<2==&DosInfo` (compute-then-compare, without dereferencing) + DateStamp; RED `M6D_BAD_BPTR` isolates the BPTR encoding; checksum `0x929C804F`). 1st M6 increment.
- **Boot screen DONE** (`src/graphics/`: kitten image "KickSlopStart" 352×272×5 = 32 colours in overscan, displayed at handoff through the graphics.library ABI; `MakeVPort` made generic N planes/M colours; serial marker **M6S** (liveness) + VISUAL discriminant (unique colours: GREEN ~18-19k vs RED one-plane ~36); RED `BOOTSCR_ONE_PLANE` isolates multi-bitplane rendering; self-checking `mk_bootscreen.py` pipeline). ⚠️ Displayed **unconditionally** at handoff for now: the real "no bootable volume" trigger remains for the strap increment.
- **Strap (romboot) — routing DONE (M6r)** then **reading+validation+execution of the bootblock DONE (C/M6y)** (`src/exec/strap.s`). M6r: `strap_boot` routes the insert-disk display through its decision. **C**: `strap_boot` now REALLY reads sectors 0+1 of DF0: (`CMD_READ` offset 0 len 1024, via `BeginIO`-30, M6w pattern), validates the "DOS" magic + **additive checksum** (end-around-carry sum of the 256 longs == `$FFFFFFFF` — ADDITIVE, not XOR like the MFM checksums), then **jumps to the boot code at +12** (A6=SysBase, A1=IORequest; dos handoff A0 ignored in C, used since 2026-11-02: see "strap" below). Bootable → returns "booted" (**M6Y**, no insert-disk); invalid checksum (formatted ADF without install = checksum 0) or no disk → returns 0 → insert-disk (**M6R**) = the REAL 1.3 trigger. RED `STRAP_FAKE_BOOTDEV` (routes without reading), `STRAP_NO_EXEC` (validates without jumping → isolates execution), `STRAP_BAD_CSUM` (rejects a good block → isolates validation). Proof: the **CBOOT** marker is emitted by the bootblock ITSELF → proves the jump. Regenerable custom bootable test ADF (`tests/mk_boot_adf.sh` + `tests/bootblock_c.s` + `tests/patch_bootblock.py`, round-trip).
- **trackdisk.device — skeleton (B1) DONE** (`src/exec/trackdisk.s`: 2nd device, AUTOINIT pri 20 → DeviceList, `Open` validates units DF0-3; serial marker **M6T**; RED `TD_NO_UNITCHECK` isolates unit validation). Foundation of disk reading.
- **trackdisk raw track read (B2) DONE** (`td_read_track0`: the ROM really READS an MFM track from DF0 via Paula disk DMA — 22 `$4489` sync words found on a test ADF; serial marker **M6U** + sync count; RED `TD_NO_DMA` isolates the arming of the DMA; harness `tests/boot_test.sh` extended with an optional floppy in DF0). 1st time the ROM accesses the disk hardware.
- **trackdisk MFM decoding (B3) DONE** (`td_decode_track`: 11 sectors × 512 bytes decoded+verified, sector 0 = bootblock "DOS\0"; serial marker **M6V**; RED `MFM_BAD_DECODE`).
- **trackdisk CMD_READ (B4) DONE** (`BeginIO` handles `CMD_READ`; serial marker **M6W**; RED `TD_READ_NOCMD`).
- **MULTI-TRACK trackdisk CMD_READ (M6z, D prerequisite) DONE**: `BeginIO` converts the byte offset into (track, sector) and loops over the touched tracks (crosses track boundaries); guards `IOERR_BADLENGTH`/`TD_DISKBYTES`. Serial proof **M6Z** = root block @block 880 (track 80, +0==T_SHORT, +508==ST_ROOT) + spanning read of blocks 10+11 (markers "SPAN0010"/"SPAN0011" straddling the track 0/1 boundary). RED `TD_NOSEEK` (always reads track 0, without crash) → M6Z absent (isolates the offset→track mapping).
- **trackdisk seek + side-select (B2b) DONE** (`td_read_track(n°)`: seek to an arbitrary track + side; proven by reading track 2 → decoded sectors carry track==2; serial marker **M6X** + TRACK= diagnostic; RED `SEEK_NOSTEP`). **trackdisk.device is now complete**: it reads any logical sector of any track of DF0.
- **trackdisk — CYLINDER-TRACKING**: `td_read_track` tracks the current cylinder (`TD_CURCYL`/`TD_CYLVALID`, per unit since DF1: `TDU_CYL`/`TDU_CYLOK`) and steps the **delta** to the target (recalibration to 0 only if the position is unknown) — CLEANLY fixes the "read after a seek read the wrong track" bug (the delta brings the head back to the right cylinder) AND removes the 85-step recalibration on every read (fast reads, required under the scheduler). RED `TD_NO_CYLTRACK` (systematic recalibration → D3B absent at WAIT=90). "Absent/empty drive" detection via the **DSKRDY timeout** (return before the seek). Multi-track `CMD_READ` offset→track wiring delivered (M6z). Debt: no invalidation on disk change (real eject/swap → periodic recalibration, M7).
- **trackdisk — SEEK/INTERRUPT RACE FIX (CIA-B)**: the seek's step pulses write `CIAB_PRB`; the MICROHZ source (CIA-B timer A, INT6) shares the SAME chip. An INT6 IRQ falling between the PRB writes of a step corrupts the head positioning → the next read **falls over** (hang). Invisible as long as the boot only reads low blocks (small seeks): exposed by a **large seek to a high block** on a real full disk (e.g. opening `flt-intro` on a Lemmings floppy). FIX = **`Disable`/`Enable` critical section around the SEEK only** (`td_read_track`, `.rd_seek`→`.rd_dma`); the downstream DMA polls `INTREQR` → no IRQ required → minimal IRQ latency (vs masking the whole read). **Cause proven by bisection, not assumed**: a PURE inter-step delay does NOT fix it (so not a settle defect), masking IRQs DOES (3/3). Non-regression: complete GREEN (D1/D3B/OFS STREAM/M7A/M7L/FORBID ATOMIC/E3/F1BOOTOK, 0 FAILED) unchanged.
- **"It boots!" (C/M6y) DONE**: see the Strap line above — the strap reads+validates+executes the bootblock of a bootable ADF, proven by the **CBOOT** marker emitted by the bootblock. First EXTERNAL (disk) code executed by the ROM.
- **LEMMINGS FAIRLIGHT CRACKTRO DISPLAYED (real game milestone)**: the ROM boots the *Holiday Lemmings 1993* floppy, its `s/startup-sequence` launches `flt-intro` (FLT cracktro), which **IS DISPLAYED ON SCREEN** (FAIRLIGHT logo + BBS list, proven by capture). It required three pieces: (1) the trackdisk seek race fix above (flt-intro, block 1597, finally loaded); (2) **graphics.library** — jump table extended to vectors 38-77 + `WaitBlit`(-228)/`OwnBlitter`(-456)/`DisownBlitter`(-462) (stubs: the intro does not use the blitter) + `LoadView`(-222) handles the **NULL view** (turns off bitplane+copper DMA instead of dereferencing address 0); (3) **exec `Supervisor`(-30)** (`library.s` + `trap3_handler` in `interrupts.s`): `trap #3` → supervisor → `jmp (a5)`; the routine (the intro) ends with `RTE`, which unstacks the trap frame → return to the caller. The intro drives copper/bitplanes/DMACON/BEAMCON0 **100% directly** in supervisor mode (no rendering through graphics.library; ActiView/copinit/LOFlist only SAVED-for-restoring, never dereferenced — GfxBase layout intact). Clean-room analysis of the bootblock + the unpacked cracktro (r2, GAME disk = outside the Kickstart firewall). Complete GREEN non-regression unchanged. **Honest scope**: it is the CRACKTRO that runs; the game `HolidayLemmings` (145 KB > 16 KB shell buffer + LoadSeg cap) remains a separate "large loader" milestone.
- **LOADING SCREEN (large file) — GATED DEMO DONE** (`src/graphics/loadscreen.s`, flag `LOADSCREEN_DEMO`): `loadscreen_demo` sets up a **View** on console.device's text bitplane (`FindName` console → repoints `CONB_BITMAP` to a 352×272 plane = fixed geometry of `gfx_MakeVPort`, stride 44; `MakeVPort`/`MrgCop`/`LoadView` through the graphics.library ABI) then writes "Chargement <name>..." (console `CMD_WRITE`, 8×8 glyphs) + a **progress bar** (one '#' per 4 KB chunk) during a **real STREAMING** read of the file (`ofs_stream_read`, data block by data block, without a whole-file buffer), then "OK". **FS-UAE boot** proof: screen capture — readable white text on a midnight-blue background (`loadscreen_final.png`). **Clean gating**: `loadscreen.o` is linked ONLY under `make VASMDEF=-DLOADSCREEN_DEMO=1 kick` (`findstring` condition in the Makefile + `xref`/trigger guarded by `ifne LOADSCREEN_DEMO` in boot.s) → the default ROM stays **byte-identical** to the commit (md5 `d4c1784c…` unchanged, zero dead code). **Goes beyond** the "visual rendering deferred" limitation noted in #3a: the console text IS displayed in a capturable FS-UAE window as soon as the View is set up with the right geometry (352×272, stride 44) — the old `gfx_text_display` did not set up the View correctly. **Honest scope**: standalone DEMO (name `bigseg` hard-coded, sets up its own display, holds the screen, DOES NOT RETURN) — NOT yet wired into `dos_loadseg`, so it does not trigger automatically "when it loads an image". *Live* wiring = follow-up (the loadscreen will have to RETURN, free its allocations, and reuse the current display instead of setting up a dedicated one).
- **TRACKDISK ON TIMING-EXACT (WinUAE / real A500) — FAST FIX** (commit 4590cb1): the ADKCON read mode was `$8400` (FAST=0 = 4 µs/bit) → Paula sampled at the wrong rate, garbage bitstream, `$4489` never matched, no read on WinUAE (FS-UAE tolerated it). Now `$9500` (= official KS1.3 read mode `$9100` SETCLR|MFMPREC|FAST + WORDSYNC). Also: no more hard failure on `/RDY` timeout (the official one never reads `/RDY`), `/STEP` pulse widened. Proven: Holiday Lemmings boots on timing-exact WinUAE, cracktro displayed, game loading started (blocks further on, ~sector 46 = next work item). Clean-room reference: `docs/analysis/trackdisk-official-timing.md`. The loadscreen **turns off bitplane+copper DMA during each `ofs_stream_read`**: on WinUAE, reading the disk with our View set up returned an empty DMA buffer; with the cut → `######`/`OK` proven on WinUAE and FS-UAE.
- **THE HOLIDAY LEMMINGS GAME STARTS (real game milestone)**: on the *Holiday Lemmings 1993* floppy (A500 512 KB chip + 512 KB slow), the startup-sequence chains `flt-intro` (cracktro) → **left click** → `HolidayLemmings` (145 KB), which loads and **displays its menu** (PLAY/QUIT/NEW LEVEL..., scroller active), proven by an FS-UAE capture (keyboard/mouse harness). Four pieces: (1) **slow RAM** (`add_slow_memory`, `memory.s`): probes `$C00000` in 512 KB blocks (probes at `$1FE`/`$3FE` = NO-OP register if custom mirror, two crossed patterns, aliases rejected), added **AT THE HEAD** of the MemList as `MEMF_FAST|MEMF_PUBLIC` → allocations without `MEMF_CHIP` go there first, chip stays for the program; serial marker `MEM SLOW KB=`. (2) **shell**: command buffer of the file's **real size** (`Lock`+`Examine` → `FIB_SIZE`, no more fixed 16 KB buffer), `Read` loop until EOF, buffer freed **before** running. (3) **LoadSeg** honours the hunks' **memory flags** (bit 30 → `MEMF_CHIP`, bit 31 → `MEMF_FAST`, `11` = V37 extended attributes → clean failure) and masks the flags **copied into the hunk id** of the body (`$400003EB` = chip BSS — this was the cause of the "?" at launch); guards `hidx`/`ref < hunkcount`. (4) **trackdisk track cache**: the sectorbuf becomes persistent (`TD_CACHEBUF`) and keeps the last decoded track (`TD_CACHETRK`), validated only if the 11 sectors are decoded AND carry the requested track no., invalidated by `/CHNG` (CIA-A PRA bit 2, read by selecting DF0 with motor OFF) — each 512-byte OFS block re-read a whole track (spin-up+seek+DMA), ~300 track reads for the executable. GREEN non-regression with and without slow RAM. **Launching a level confirmed by the user** (2026-10-18, manual test; no automated proof in the harness). **Honest scope**: without slow RAM the game does not fit in memory (as on a real 512 KB A500).
- **WORKBENCH 1.3.3 — STEP 1: DOS NAMES, ASSIGNS, CLI, TRAPS (SetPatch runs)**: (1) **name resolution** (`dos_resolve`, `dos_lib.s`): "xxx:rest" → DosList node (case-insensitive); assign (DLT_DIRECTORY) → its lock + its handler, "rest" is passed on; device/volume → handler, lock 0, full name; ":rest" → root of the current volume; without ':' → relative to `pr_CurrentDir` (lock 0 → `pr_FileSystemTask`, otherwise DF0:). Unknown prefix → `ERROR_DEVICE_NOT_MOUNTED`. Open/Lock finally pass the **parent lock** (ARG2 of FINDINPUT, ARG1 of LOCATE_OBJECT); BSTR names up to 255. (2) **OFS**: `ofs_name_to_block`/`ofs_stream_open` start from the lock's directory ("xxx:" → root, empty path → the directory itself, empty component "/" → parent via long[125], trailing '/' neutral). (3) **DosList**: DeviceNode named `DF0`; when the initial CLI starts, `dos_boot_assigns` creates the **volume** node (name read by Examine of the root), the assigns **SYS: C: S: L: DEVS: LIBS: FONTS:** (if the directory exists) and `pr_CurrentDir` = root. (4) **Initial CLI**: `pr_CIS`/`pr_COS` = console FileHandle, **`pr_CLI` = CommandLineInterface** (without it, C startup code believes it was launched by the Workbench and waits for the WBStartup message → hang), `cli_CommandName`/`cli_Module`/`cli_ReturnCode` kept up to date; commands looked up as is then in **C:**; CLI calling convention (a0 = arguments terminated by '\n', d0 = length, 4(sp) = stack size, **`pr_ReturnAddr`** pointing to this long: `exit()` finds the entry stack there); redirections `>`/`<` and `;` comments removed from the arguments; CLI stack 8 KB. (5) **CPU exceptions** (`interrupts.s`): vectors 2-11 and TRAP #4-15 → trap no. pushed → `tc_TrapCode` (0 → `ExecBase.TaskTrapCode`); default handler = "SOFTWARE FAILURE trap= pc= addr= code= task=" on serial then task put on hold (before: jump to some arbitrary address, machine frozen). **Shape imposed by SetPatch**: vector n → `bsr.s` of a table (2 bytes/vector), common routine = `subi.l` 6 bytes (→ 2n) then `lsr.w 2(sp)` (`$E2EF`); SetPatch checks this word (otherwise deliberate crash) and hooks its FPU stubs there. (6) **exec `RawDoFmt` (-522)** (`rawdofmt.s`): %[-][0][width][.limit][l]d/x/s/c as on 1.3 (no u/b since the exec-rawdofmt-v34 rework, see the console/raster list below), a3 restored; self-test "RAWDOFMT OK" (RED verified). Proof: on the *Workbench 1.3.3* disk, `c:SetPatch` (found via C:) runs in full, displays its messages and returns; the startup-sequence then stops at `AddBuffers` (a **BCPL** command → step 2). **Honest scope**: `SetFunction` not implemented → the fixes announced by SetPatch are not really installed; no layers.library; no real redirection nor NIL: yet.
- **WORKBENCH 1.3.3 — STEP 2: BCPL RUNTIME (`src/dos/bcpl.s`)**: BCPL call/return (A5 = `bcpl_call`, multiply at +$10, divide at +$12; A6 = `bcpl_ret`), global vector of the CLI (804 bytes, slots −50..+150, GV[0] = 150, undefined slots = stubs "BCPL GLOBAL xxxx NON IMPL" on serial) in `pr_GlobVec`, and **runtime segment in BCPL format** (`(global, offset)` table + max at the end of the hunk) published in the **segarray** `pr_SegList` = [1, runtime]: the startup stub of the c: commands (hunk 0, identical in all of them) creates a PRIVATE GV there through findsegarray/getvec/globin and installs the runtime into it, then its own seglist. ~60 globals: stop, result2, taskid, level/longjump, getmem, globin, getvec/freevec, parentdir, testflags, rootstruct, delay, sendpkt (the argument frame IS the DosPacket), currentdir, rdch/unrdch/wrch, findinput/findoutput, select/end*, input/output, writet/newline/writed/writen/writehex/writeoct/writes/**writef**, capitalch/compch/compstring, **rdargs/rditem/findarg**, load/unloadseg, makedevnode/finddevinfo, callexec/calllib, findsegarray, deleteobj/createdir (failure: read-only FS), endstream, deviceproc, fault (fallback "Error code %N"), splitname, locateobj/freeobj/lock, getlong/putlong, copydir, errorreq (FALSE), copystring, findcli, copyvec. The CLI launches each command as **runcommand** (spec §4.3): dedicated stack of `cli_DefaultStack` longs (1000), [old SP][size] at the top, `pr_ReturnAddr` → size, arguments injected into the input FileHandle (`fh_Buf`/`fh_Pos`/`fh_End`, restored on return), A1/A2/A3/A4/A5/A6 set. An undefined slot of a command GV is worth `$474C0001+2n`: the address fault directly gives n = (addr − $474C0001)/2. Handler: ACTION_MORE_CACHE (accepted), ACTION_PARENT, ACTION_COPY_DIR. dos: jump table completed up to −222 (Delay, WaitForChar, ParentDir, IsInteractive, Execute — the call beyond DateStamp fell below the table: SetClock's fault). exec AddTask no longer overwrites `ln_Type` (processes stay NT_PROCESS). SOFTWARE FAILURE also displays `cmd=`, `a6=`, `(usp)=`. Spec: `docs/analysis/bcpl-runtime-v34.md` (clean-room reviewed, sections 1-13). **createproc (33) + background CLI (Run)**: `bcpl_proc_entry` (spec §2.4: stack filled with `$ABABABAB`, base frame, GV[12], globin of each segment of the segarray, wait for the startup packet, `start(pkt)` with `pr_ReturnAddr` set for `stop`, RemTask on return); the GV is **shared** with the parent CLI (as per the spec); `rn_TaskArray` (20 slots) allocated by dos, `pr_TaskNum`; qpkt/returnpkt/taskwait, runcommand (121) as a global. Fixes revealed by Run: **getlong/putlong(i, base[, v])** = long at `base + 4*i` (spec §8.1 said "offset in bytes", contradicted by Run); **FileHandles are getvec blocks** (size at −4) because BCPL commands build and close them (Run's in-memory FileHandle) — Open allocates with getvec, Close frees through the header; the CLI **reinstalls its streams** around each command (before: selectinput(cli_StandardInput), after: selectoutput(cli_StandardOutput)/selectinput(cli_CurrentInput), spec §4.2.3/§4.4); **Delay blocks on timer.device** (VBLANK unit, port and request on the stack) instead of a busy wait that starved the background CLI during `wait`; the handler fills the **FIB like a packet handler**: name and comment as **BSTR**, `fib_Protection`, `fib_EntryType`, `fib_NumBlocks`, `fib_Date` (Shell-Seg reads the protection of a file found through the search path); the Examine/ExNext LVOs convert BSTR → C string (like AROS's `fixfib`). Proof (WB 1.3.3, FS-UAE): SetPatch, **AddBuffers**, **cd c:** (BCPL), echo, FastMemFirst, BindDrivers, SetClock, FF, **resident** ×2, **mount newcon:**, **failat**, then **run execute s:StartupII** creates "Background CLI" (`[CLI 2]`), which runs **Execute** and the six **resident** commands of StartupII (return code 0 for each, temporary trace of the command names); it stops at `makedir ram:t` (code 10: no RAM: device) and the script is abandoned (failat); the main CLI waits in `wait 5 mins`. **Honest scope**: no starting of BCPL handlers (global 112: RAM: = `L:Ram-Handler`, NEWCON:), read-only FS, unbuffered writef, C:FAULT not launched.
- **WORKBENCH 1.3.3 — STEP 3: DEVICE HANDLERS (RAM:, PIPE:) AND EXEC I/O**: (1) **`bcpl_starthandler`** (`bcpl.s`, global 112, spec `docs/analysis/handlers-v34.md` + `bcpl-runtime-v34.md` §13.3) called by `dos_resolve` for any DLT_DEVICE node without a task (hence by Open/Lock/CreateDir/... and by `deviceproc`): loads `dn_Handler` into `dn_SegList` (only once); `dn_GlobalVec = -1` → **C handler** (process launched on the code of the first hunk, stack in bytes); otherwise **BCPL handler**: segarray `[3, runtime, 0, seglist]`, shared GV (`dn_GlobalVec`) or **`makeglobvec`** (global 13: max of the segments' "max" values, floor 15, slots −50..max), `createproc` (stack in longs); synchronous startup packet (Arg1 = BSTR of the full name, Arg2 = `dn_Startup`, Arg3 = node, Res2 = GV); success if Res1 ≠ 0, Result2 := `dn_Lock`; `dn_Task` is never written by dos (the handler does it if it wants to be shared). The core of createproc is factored out (`rt_createproc`). (2) **RAM node** created when the initial CLI starts (`ba_ramnode`: `L:RAM-HANDLER`, stack 300 longs, pri 0, new GV); Ram-Handler writes `dn_Task` itself and creates the "RAM DISK" volume. (3) **exec** (`src/exec/io.s`): **OpenDevice / CloseDevice / DoIO / SendIO / CheckIO / WaitIO / AbortIO** (AutoDocs; OpenDevice only searches the DeviceList) and **CopyMem / CopyMemQuick** (Ram-Handler copies all its data with CopyMem, global 156, which it defines itself). timer.device now handles **TR_GETSYSTIME / TR_SETSYSTIME** (system time = reference + VBL_COUNT/50) and rejects the other commands (IOERR_NOCMD), replying if the request is not quick; TR_ADDREQUEST clears IOF_QUICK (otherwise DoIO returned immediately — SetClock blocked). (4) **dos**: LVOs **DeleteFile (−72), Rename (−78), CreateDir (−120)** through packets (factored `dos_namepkt` with Lock; `dos_sendpkt` passes ARG4); real globals **createdir/deleteobj/rename**, **setio (6), doio (21), sendio (22), opendevice (31), closedevice (32), setflags (36: `break`), datstamp (86)**. **errorreq (114) returns TRUE** = abort (c:Dir loops on ExNext as long as errorreq returns 0: the spec's "TRUE = retry" was inverted). (5) **LoadSeg** ignores HUNK_NAME / HUNK_DEBUG / HUNK_SYMBOL (MountMF starts with a HUNK_NAME). (6) **shell**: empty line or comment alone after spaces (rest of line ";...") ignored instead of displaying "?". Proofs (FS-UAE): the **complete Workbench 1.3.3 startup-sequence** runs — StartupII in the background CLI (makedir/assign on RAM:, mount speak:/aux:/pipe:, resident remove, **`break 1 C`** interrupts the main CLI's `wait`: `**BREAK`), then path, **SYS:MountMF** (CrossDOS), LoadWB (no effect: no workbench/layers), endcli ("CLI process 1 ending"), without any "NON IMPL" or fault; test disk (copy of the ADF, startup-sequence replaced): `copy` to RAM:, `type`, `makedir`, `dir`, `rename`, `list`, `delete` correct on RAM:; **PIPE:** (C handler): `run copy s:StartupII to pipe:x` + `type pipe:x` transfer the whole file up to EOF. **Honest scope**: NEWCON: (global 50 openwindow + console.device on a window) and AUX:/SER:/PAR:/PRT: (serial.device/parallel.device to be loaded from DEVS:, no device loading from disk) cannot be started; ROM CON/RAW/SER/PAR/PRT nodes not created; LoadWB has no effect.
- **WORKBENCH 1.3.3 — STEP 4: DEVS: DEVICES, AUX:, NEWCON:**: (1) **loading from disk** (`src/exec/ramlib.s`, ramlib's role): OpenLibrary / OpenDevice of a name absent from the lists, called by a process, do `LoadSeg("LIBS:nom" / "DEVS:nom")`, look for the ROMTag (RT_MATCHTAG = itself) in the segments and call `InitResident(romtag, seglist)`; failure -> UnLoadSeg. (2) **exec**: AddLibrary/RemLibrary/AddDevice/RemDevice (a module that does its own MakeLibrary registers through AddDevice), **complete InitStruct** (prior clearing, forms dd = 00/01/10/11, counter, re-alignment: only INITBYTE/WORD/LONG were handled), **level 1/4/5 autovectors** (TBE/DSKBLK/SOFTINT, AUD0-3, RBF/DSKSYNC: enabled and pending sources -> SetIntVector's exclusive handler, which acknowledges INTREQ itself; without a handler -> acknowledged; trackdisk and the serial console poll with INTENA off). (3) **misc.resource** (`src/exec/misc.s`, pri 70): AllocMiscResource / FreeMiscResource (serial/parallel units) — without it serial.device's init fails. RESMAX raised to 24. (4) **intuition**: GetPrefs / GetDefPrefs (default V34 Preferences, 232 bytes: 9600 baud, 8N1 — serial.device reads its rate there when opened), **minimal** OpenWindow / CloseWindow (Window structure filled from the NewWindow, without layer, rastport or rendering). (5) **console.device**: a request coming from OpenDevice (io_Unit = the window) follows standard exec semantics (ReplyMsg reply outside IOF_QUICK, CMD_READ queued until a character arrives, AbortIO); the historical synchronous callers (null io_Unit: conhandler, probes) keep the immediate behaviour; ESC/CSI sequences ignored when rendering. (6) **expansion.library**: vector table completed to the V34 set (up to AddDosNode −150: real Set/GetCurrentBinding, Obtain/ReleaseConfigBinding with no effect, the rest neutral) — it stopped at −84 and BindDrivers, now able to load icon.library, called ObtainConfigBinding (−120) below the jump table. **dos Lock**: the `dos_namepkt` factoring overwrote the caller's d3 (mode copied before saving) — BindDrivers then re-read IconBase at $FFFFFFFE; ARG3 now goes through d2. (7) **BCPL**: global 50 **openwindow** (the spec's NewWindow: Flags $21007, Min 120x50, WBENCHSCREEN) with **GV[92] = IntuitionBase** set in the CLI's GV. SOFTWARE FAILURE also displays the USP value. Proofs (FS-UAE, copies of the WB 1.3.3 ADF): **AUX:** — `copy s:StartupII to aux:`: Aux-Handler (BCPL, shared GV) -> serial.device **loaded from DEVS:** -> the text comes out on the serial line; **NEWCON:** — `copy s:StartupII to newcon:0/0/640/100/Test`: Newcon-Handler opens its window (global 50), console.device on the window, CMD_WRITEs completed, pending CMD_READ aborted on closing, CloseWindow, the script continues. Complete WB 1.3.3 boot: **BindDrivers runs in full** (icon.library loaded from LIBS:, examination of SYS:Expansion), **LoadWB** answers "Cannot find resident tag for workbench.task" (resident module absent: next step). **Honest scope**: no display of windows (no layers.library nor Workbench screen: console.device's text goes into its single bitplane, shared by all windows, not read back by the harness), NEWCON keyboard reading not proven, ROM CON/RAW/SER/PAR/PRT nodes not created (CON: would require the ROM's BCPL console-handler), SetIntVector does not return the old vector, ramlib reserved for processes.
- **WORKBENCH 1.3.3 — STEP 5: workbench.task RESIDENT (LoadWB)**: (1) **`src/dos/workbench.s`** (spec `docs/analysis/workbench-task-v34.md`): ROMTag NT_TASK **without a class flag** (present in ResModules for FindResident, never initialised at boot); LoadWB does CreateProc with the seglist BPTR(ROMTag+42) -> fake segment at ROMTag+40 (link 0) and entry point at ROMTag+44 (ROMTag aligned on 4). The process renames itself "Workbench" (LoadWB finds it again through FindTask), moves to priority 1, gives itself a fake CLI (pr_CLI; the path received, message +$14, goes into cli_CommandDir), **replies immediately** to LoadWB's message (without a reply LoadWB stays blocked in WaitPort), then serves a public "Workbench" port by replying to every message, and lives indefinitely like the real one. (2) **exec InitCode filters by class**: only initialises the residents whose RT_FLAGS have a bit in common with startClass; all our ROMTags now carry **RTF_COLDSTART** and the boot calls InitCode(RTF_COLDSTART) (before: startClass ignored, d0 overwritten). (3) **exec AddPort initialises the message list** (NEWLIST, AutoDoc). Proof (FS-UAE, WB 1.3.3): "Cannot find resident tag for workbench.task" disappears; LoadWB launches the Workbench, receives its reply and returns; the startup-sequence ends with endcli. **Honest scope**: **minimal** Workbench, **without a desktop** — no Workbench screen, backdrop window, disk icons, menus or tool launching (the real one opens dos/graphics/layers/intuition/mathffp/icon and restarts the machine if one of them is missing: layers.library, mathffp.library, the real Intuition screens and windows, InitGels, OpenFont/Text are still to be done).
- **workbench.task started by LoadWb 1.2 (2026-12-12)** (spec workbench-task-v34 §1.5): the ROMTag carries three
  process entries, as the real one: ROMTag+28 (LoadWb 1.2, seglist BPTR(ROMTag+26)), ROMTag+36 (LoadWb 1.2 `-debug`,
  BPTR(ROMTag+34)) and ROMTag+44 (LoadWB 1.3.3, BPTR(ROMTag+42)); only the last one waits for and replies to the
  startup message. Before, every entry slid into the 1.3.3 path and the Workbench waited forever on pr_MsgPort for a
  message LoadWb 1.2 never posts (Defender of the Crown's disk: empty Workbench screen). Probe
  `tests/loadwb12_probe.sh` (variants n/d; fails on the old ROM); the game disk now shows its Defender1 icon and the
  "Workbench release 1.2." title, and WB 1.3.3 still boots to its desktop.
- **Disk controller shared through disk.resource (2026-12-12)** (spec resources-v34 §2.3, trackdisk-official-timing
  §3.2): trackdisk no longer takes the DSKBLK vector; its end-of-DMA handler (`td_dskblk_int`) sits in each unit's
  `dru_DiscBlock` and is reached through disk.resource's relay to `dr_Current`. trackdisk holds the controller
  (`td_getunit`, nesting count `TDB_HOLD`) for the whole of every request and around its track reads/writes outside
  requests, and its VBlank motor server leaves the motors alone while any driver holds the controller. The relay
  now passes exec's a0 (custom chips) and d1 unchanged. Before, a program that took the controller with GetUnit and
  ran its own DMA never got its DSKBLK (trackdisk's vector swallowed it) and could see its drive's motor switched
  off by trackdisk: Defender of the Crown's protection track read hung on Wait. Probe `tests/dskblk_probe.sh`
  (fails on the old ROM; DSKBYTR showed the DMA still running), and the game now reaches its title from its disk.
- **What a bootblock receives, and trackdisk's own stack (2026-12-27, issue #49)** (spec uae-hd-boot-v34 §3 item 1):
  `strap_boot` allocates one chip RAM block (request, reply port, bootblock), opens trackdisk.device unit 0 on that
  request and reads with DoIO; every way back closes the device and frees the signal and the block, with io_Device and
  the signal bit restored in case the boot code changed them. Before, the request had no io_Unit and no reply port:
  Batman Rises compares its io_Unit with the units it opens to find its boot drive, found none, and its loader
  selected no drive. trackdisk's `BeginIO` runs on a 1,024-byte stack in the device base (`TDB_STK`) as soon as it
  owns the device semaphore, where 1.3 hands the request to a unit task: the caller's stack only holds `sem_obtain`
  (`semaphores.s`, the body of ObtainSemaphore with 16 bytes above its Wait) and one task-switch context. The
  semaphore is released under Forbid, and Permit only comes once the task is back on its own stack. A nested request
  (nest count above 1: a change interrupt that sends a command itself, `CHGINT` in `tests/tdcode_probe.sh`) stays on
  the stack it was sent from. A read used 230
  bytes of the caller's stack, now 118 at most, also when another task holds the drive; Eon's bootblock leaves 128,
  just above the sizes of its next stage, which our read overwrote. Highest use of `TDB_STK` seen: 281 bytes (OFS
  writes). Probe `tests/bootio_probe.sh` (a bootblock; its five checks fail on the old ROM).
- **WORKBENCH 1.3.3 — STEP 7: AMIGASLOPDOS AT STARTUP AND DESKTOP**: (1) **AmigaSlopDOS window** — the initial CLI opens its console under the name `CON:0/0/640/200/AmigaSlopDOS` (Arg3 of FINDINPUT); the console handler (`conhandler.s`) then opens a window on the Workbench screen (`con_openwin`: geometry and title read from the name, flags of a CON: window) and renders output and echo there through console.device (the serial mirror stays for the harness); named openings are counted, the last END closes the window — the CLI sends it when EndCLI has moved it to the background (`cli_Background`); after that the fallback serial shell no longer reads the keyboard (end of the double consumption). The test banner "E2 SHELL READY" goes directly to serial; the built-in `echo` behaves like c:Echo (without enclosing quotes, newline). (2) **project theme** — colour 0 apple green ($7C3), colour 2 pure black (replaced on 2026-11-04 by the CDE colours of issue #24: Sun/Solaris purple $A9C, cream $FFE, black $000, slate blue $78A, mauve pointer $A57), titles in pen 2 (the Workbench's DetailPen), console text on pen 2 by default. (3) **intuition without layers** — a window only clears the part of its rectangle that no window placed in front covers (`it_clearvis`, sweep by segments); on closing, the screen bar and the frames of the uncovered windows are redrawn if they are not covered, and these windows receive **REFRESHWINDOW**; **minimal IDCMP** (UserPort created if IDCMPFlags ≠ 0, IntuiMessage embedded in the window, reused once replied to); **BACKDROP** window placed at the back; `DrawImage` (−114, planes according to PlanePick/PlaneOnOff, same-colour segments), `AllocRemember`/`FreeRemember` (−396/−408); a screen loads its 32 colours. (4) **mouse pointer** — graphics: SPR0-7 pointers at the head of the master copper list (empty sprite by default, rewritten by LoadView, modifiable by ChangeSprite), sprite DMA, `GetSprite`/`ChangeSprite`/`MoveSprite` (−408/−420/−426, coordinates relative to the display window of the active ViewPort); intuition: arrow drawn for the project (colours 17-18), channel 0, moved by the pointer handler (`it_ptrmoved`, ib_MouseX/Y), now also installed on the floppy boot (`ptr_wire`). (5) **desktop** (`workbench.task`) — borderless BACKDROP background window under the screen bar (IDCMP REFRESHWINDOW; SIMPLE_REFRESH since 2026-11-04, like the drawer windows, so no layer backing store: issue #22), boot disk icon read by the **disk's icon.library** (`GetDiskObject("SYS:Disk")`) drawn by DrawImage at the top right (no position stored in Disk.info) with the volume name (Examine of SYS:) centred below; skipped as long as a window placed in front covers it, redrawn on REFRESHWINDOW. (6) **interaction** — the pointer handler passes the left button on to intuition (`it_button`): frontmost window under the pointer, close gadget -> **CLOSEWINDOW**, otherwise activation + **MOUSEBUTTONS** (SELECTDOWN/SELECTUP, relative coordinates, timestamp taken from the VBlank counter); pool of 4 IntuiMessages per window; **DoubleClick** (−102). The Workbench selects the disk icon on click (inverted rectangle), opens it on double-click: disk window (geometry from the DrawerData of Disk.info, title = volume name) with the root's icons (Examine/ExNext, `nom.info` -> GetDiskObject, positions from the .info files, name below), drawn within the inner bounds of the window; the close gadget closes it and the desktop is repaired. (7) **graphics** — `BltBitMapRastPort` (−606, CPU copy byte by byte with shift, clipped, NULL plane = 0 / −1 = 1): DrawImage builds a temporary BitMap and makes a single call (the old pixel-by-pixel rendering was visibly slow on WinUAE); BPLCON2 = $24 (sprites in front of the playfields: the pointer no longer goes under the title bar). (8) **floppy inserted on the insert-disk screen** — process `disk_watch` (pri −1): every 0.5 s `td_disk_present` (read of /CHNG; if it is low, a step pulse — the drive's "click" — re-arms the latch then re-read); drive seen empty then floppy present -> cold restart (Supervisor: RESET + jump to the ROM entry, in the same long word); a non-bootable floppy already present does not cause a loop. (9) **chip RAM** — MakeLibrary, the resident table and the demonstration tasks move to MEMF_PUBLIC (slow RAM first), console.device's historical bitplane is only allocated at the first write: Holiday Lemmings (chip hunk of 363 KB + 37 KB) gets its room back despite the Workbench screen. Proofs (FS-UAE, copy of WB 1.3.3, production ROM): green AmigaSlopDOS window with black text during loading (SetPatch, FastFonts...), closed at `endcli`; green desktop with title bar, "Workbench1.3" icon and red pointer; mouse driven by xdotool: double-click -> disk window with its 8 icons, click on the close gadget -> closed, desktop repaired; disk_watch: empty drive -> 0 continuously, non-bootable floppy -> present without restart, restart path proven (test ROM). **Honest scope**: no layers.library (SetPatch reports it), no OpenFont/topaz (FastFonts reports it), no menus, nested drawers, tool launching or scrolling of drawer windows (MountMF cut), no Ram Disk icon; the contents of an uncovered window not subscribed to REFRESHWINDOW are not restored; real insertion of a floppy could not be simulated under FS-UAE (key action not working): to be confirmed under WinUAE.
- **M7+ (MISSING RESIDENT MODULES) AND L4 (INTUITION ON LAYERS)**: (1) **new residents** — `mathffp.library` (`src/exec/mathffp.s`, pri 0, AUTOINIT, 12 FFP functions at LVOs −30..−96); `disk.resource` (`diskres.s`, pri 70: AllocUnit/FreeUnit, GetUnit with a `dr_Waiting` queue and GiveUnit that replies to the next requester, GetUnitID read from CIA-B at startup for DF1-3, DSKBLK/DSKSYNC/index relays to the current DiscResourceUnit); `potgo.resource` (`potgo.s`, pri 100: AllocPotBits/FreePotBits/WritePotgo); `keyboard.device` (`kbddev.s`, pri 60: READEVENT with a 16-event buffer and pending requests served by `kbd_devevent` called from the keyboard interrupt, READMATRIX, CMD_CLEAR, AbortIO, ADD/REMRESETHANDLER); `audio.device` (`audio.s`, pri 40: allocation by precedence with channel stealing and locks, DMA WRITE with cycles counted by the AUDn interrupts, WAITCYCLE, FINISH, PERVOL, STOP/START, FLUSH, RESET, READ, CLEAR, UPDATE, AbortIO). RESMAX goes to 32. (2) **exec** — signal semaphores (`semaphores.s`: Init/Obtain/Release/Attempt/Add/Rem/FindSemaphore, LVOs −558..−606; the releasing Release hands ownership directly to the first queued requester). (3) **graphics** — regions (`src/graphics/regions.s`: NewRegion, DisposeRegion, ClearRegion, Or/And/Clear/XorRectRegion, Or/Xor/AndRegionRegion; common union, difference and intersection engine over RegionRectangle lists); general `BltBitMap` (minterms, line buffer if source = destination), ReadPixel, LockLayerRom/UnlockLayerRom; all drawing in a layered RastPort goes through its ClipRects (layer lock taken by the call; ScrollRaster by pairs of ClipRects, a hidden source marks damage). (4) **`layers.library`** (`src/graphics/layers.s`, pri 31, 28 LVOs −30..−168, offsets checked against the Free Pascal unit `layers.pas`): simple, smart (saving of hidden parts; superbitmap treated as smart) and backdrop layers; rebuilding of the ClipRects on every stack change, uncovered background cleared, DamageList relative to the layer, BeginUpdate/EndUpdate, Move/Size/Upfront/Behind/MoveLayerInFrontOf/DeleteLayer, WhichLayer, SwapBitsRastPortClipRect, locks. (5) **L4** — intuition opens layers.library; a screen carries its LayerInfo and a simple backdrop layer for its bar; OpenWindow creates the window's layer (simple or smart according to the flags, a superbitmap being treated as smart; at the back if BACKDROP); CloseWindow destroys it and redraws; new functions WindowToFront/WindowToBack/MoveWindow/BeginRefresh/EndRefresh; step 7's clearing by segments (`it_clearvis`) disappears. (6) **fix of a latent memory overwrite** (`shell.s`): the BCPL command stub places the base of its frames at (top − 4) − size; the stack the shell allocated was exactly "size" bytes, so the first frame overwrote the last long of the previous memory block. At Workbench boot, it was the "old SP" slot of Execute's stack -> SOFTWARE FAILURE, depending on the ROM layout only (adjacent blocks). The block now has one more long (like runcommand's getvec vector). Boot probes: MATHFFP OK, DISKRES OK, POTGO OK, KBDDEV OK, AUDIO ALLOC OK, AUDIO PLAY OK, SEM OK, SEM WAIT OK, REGIONS OK, LAYERS OK (the last two compared pixel for pixel with a Python model). **Honest scope**: SetFunction remains a stub (SetPatch's fixes are not installed); no SizeWindow; neither ObtainSemaphoreList/Procure/Vacate nor InstallClipRegion.
- **WORKBENCH STEP 8 (INTERACTION)**: (1) **intuition** — task "intuition input" (pri 20) fed by an event ring filled by `it_event` (called by the pointer handler for each RAWMOUSE; movements are only reported during tracking); click: activation of the window hit (BACKDROP included), system gadgets (close -> CLOSEWINDOW, depth -> WindowToBack/Front, WINDOWDRAG title bar -> moving, size gadget -> resizing), otherwise MOUSEBUTTONS. Moving and resizing under LockLayers with an XOR ghost frame, applied on release. `SizeWindow` (−288: SizeLayer, borders and gadgets redrawn, NEWSIZE, repair) and `WindowLimits` (−318). **Menus** (`src/intuition/menus.s`): SetMenuStrip/ClearMenuStrip/ItemAddress/OnMenu/OffMenu/PrintIText/IntuiTextLength; right button -> menu bar and dropped-down menu in simple layers, highlighting by complement, inactive items ghosted by stripes, MENUPICK (menu/item code, NOSUB) on release, CHECKIT/MENUTOGGLE. (2) **gameport** — right button read on POTINP bit 10 (POTGO $0C00 via potgo.resource), IECODE_RBUTTON. (3) **graphics** — fast path of `BltBitMap` for the simple byte-aligned copy (restoring a window ×6 faster); fix of `lr_fill` (a0 overwritten by lr_damage -> infinite loop when a smart layer grows). (4) **dos** — `Execute` (global 101 and LVO): command passed to C:Run through the resident segment "CLI"; `CreateProc` inherits the global vector and frees its block when the process exits; stack of a process: last long = size, pr_ReturnAddr points to it (contract of the C startup code); `NIL:`; buffered writing (512 bytes per FileHandle, flushed before Read/Seek/Close); BCPL globals 3/4/5 (mult/div/rem). (5) **workbench.task** — up to 6 open drawers (double-click on a drawer, nested), resizable drawer windows, icons drawn as loading proceeds, launching of tools and projects through a WBStartup message (LoadSeg + CreateProc, freeing when the message comes back), Workbench menus (Open, Close), Disk (ghosted), Special (Redraw). Proven under FS-UAE: nested System drawer, double-click on Shell -> interactive AmigaShell (`echo`, `dir`), moving and resizing windows, menus, closing by gadget and by Workbench/Close. **Honest scope**: no icon dragging, nor Info/Rename/Discard/Format; repair after closing in 4 to 6 s; a launched tool takes 30 to 60 s to appear (floppy access); OpenFont/topaz and InitGels are still to be done.
- **STEP 9 — FONTS AND GELS**: (1) **fonts** (`src/graphics/text.s`) — topaz 8 is a real TextFont: hand-authored glyphs from `font8x8` also emitted in strike format (`topaz8_strike`, modulo 98, default glyph after HiChar) by `tests/mk_font8x8.py`; ROM template copied into RAM at graphics init, linked into `gb_TextFonts` (public offset 140) and set as `gb_DefaultFont` (154), GfxBase raised to 158 bytes. OpenFont (case-insensitive name, closest height, counted accesses), CloseFont, AskFont, AddFont, RemFont, AskSoftStyle/SetSoftStyle (bold and underline), AllocRaster/FreeRaster. Text/TextLength read the RastPort's font (CharLoc/CharSpace/CharKern, rp_TxSpacing, glyphs up to 32 pixels); fast path kept for aligned 8-pixel glyphs in JAM2. (2) **GELs** (`src/graphics/gels.s`) — list sorted by (Y, X) between two sentinels, Bobs drawn by rows of pixels (`gfx_putrow` from draw.s, through the layers) with background saved/restored, OVERLAY mask, PlanePick/PlaneOnOff; InitMasks, DoCollision (borders then pairs by CollMask, routines called with the C convention), animation (AddAnimOb, Animate with sequence change, Get/FreeGBuffers, InitGMasks). Boot probes FONTS OK and GELS OK. **Honest scope**: hardware VSprites not displayed; Before/After order, double buffering and italics not handled; Bob rendering per pixel (correct, not fast). Measurement (VBL_COUNT, production ROM): closing a drawer window costs ~1.4 s in DeleteLayer (phase A: copying back all the saves of the smart layers) and ~0.2 s in the intuition repair.
- **SETPATCH 1.38 / SYSINFO 4.4 — COMPLETE V34 EXEC**: (1) **34 missing exec LVOs** (`src/exec/execmisc.s`, AutoDocs):
  SetFunction (real: JMP rewritten, LIBF_CHANGED, sum recomputed), SumLibrary, Cause + software interrupt
  queues (ExecBase SoftInts since 2026-11-10, level 1 SOFTINT server, masking by INTENA and not Disable since callable from an
  interrupt), Alert (serial message "Software Failure / Recoverable Alert", stop if dead-end), SetSR,
  SuperState/UserState, GetCC, RemIntServer, AllocEntry/FreeEntry, SetExcept, AllocTrap/FreeTrap, RemResource,
  RawIOInit/RawMayGetChar/RawPutChar, Obtain/ReleaseSemaphoreList; `src/exec/memory.s` reworked: AllocMem/FreeMem
  rest on **Allocate/Deallocate** (per MemHeader), plus **AllocAbs** and **AddMemList**. Still `_unimpl`: the
  private ones (ExitIntr..Exception), Debug, Procure/Vacate, SumKickData. (2) **Alert vector relayed in RAM**
  (`EXEC_ALERTSTUB` $766): SetPatch only replaces Alert if the old vector is in ROM, and its replacement jumps
  into the 1.3 ROM's code; outside the ROM, it cancels its own fix. (3) **DeleteLayer in three steps**
  (`ly_dl_lock`/`ly_dl_remove`/`ly_dl_unlock`, arguments on the stack) behind an entry word + branch: SetPatch's
  DeleteLayer finds these three routines (shape checked on the binary). (4) **Shell**: on return from a
  command, only the seglist still in `cli_Module` is unloaded (SetPatch sets it to 0 to stay resident; unloading
  it left its replacements pointing into reused memory → simultaneous crashes of all the
  tasks); redirection `> nom` with a space accepted. (5) **GfxBase with the public V34 layout** (LOFlist +50,
  Modes +158 updated by LoadView, VBlank, system_bplcon0, DisplayFlags = PAL +206, normal dimensions,
  MicrosPerLine); private fields (sprites) moved after the public part (they occupied copinit/cia/blitter/
  LOFlist). (6) **CIA TODs started** in `cia_init` (CRB ALARM = 0, TODHI, TODMID, TODLO last, by MOVE:
  CLR would read TODHI and freeze the reading) — SysInfo waits under Forbid for the CIA-A TOD to advance by 60.
  (7) **DF0 FileSysStartupMsg** (`boot.s`, `FSSM_*` from `dospkt.i`): dn_Startup = BPTR of an FSSM (unit 0,
  fssm_Device = BSTR "trackdisk.device" + NUL, fssm_Environ = DD DosEnvec of 13 longs in ROM, flags 0), like
  V34 (`handlers-v34.md`). It was 0: SysInfo read the device name through an FSSM at $0 and its unbounded string copy
  swept the whole memory (custom registers included → grey screen, $FC/"f" bytes on serial). Diagnosed
  with a write breakpoint on SERDAT in FS-UAE's console debugger (`console_debugger`, F12+D injected).
  **Result**: SysInfo 4.4 displays its whole page (CLOCK FOUND, STD AGNUS 512K, PAL, STD DENISE, 15.72 kHz,
  EClock 709379, 50/50 Hz).
- **STEP 10 — TEXT GADGETS AND RENAME**: (1) **STRGADGET** (gadgets.s, public StringInfo structures): a click
  in the gadget or `ActivateGadget` (LVO -462) makes it the active text gadget (IB_STRGAD/IB_STRWIN, cursor placed under
  the click, text copied into the undo buffer, GADGETDOWN if GADGIMMEDIATE). The **keyboard** is routed to it by the
  pointer handler (input.device, pri 50, before the console): as long as a text gadget is active, each RAWKEY is
  neutralised (IECLASS_NULL, the console does not receive it) and the pressed key goes into the ring of intuition's input
  task (code IT_KEYCODE + keycode, qualifier), which applies it (`str_key`): insertion (kbd_cook),
  Backspace, Del, arrows (Shift: start / end), Right Amiga + X (clear) / + Q (undo), Return / Enter
  (LONGINT converted into si_LongInt, GADGETUP if RELVERIFY). A click outside the gadget deactivates it without a message;
  closing the window / RemoveGadget forget it. Rendering: text visible from si_DispPos (which follows the cursor),
  cursor in COMPLEMENT (since 2026-11-09 also STRINGCENTER/RIGHT and the GADGHBOX/GADGHIMAGE/GADGHNONE cursors, see
  "String gadget display"). Scope: no ALTKEYMAP.
  (2) **Workbench Rename** (workbench.s, `wb_rename`): "Rename" window with a prefilled and activated text gadget;
  Return renames the object then its ".info" and re-reads the drawer, the close box cancels. Proven under FS-UAE
  (prod ROM, WB disk): drawer Empty renamed "Vide", checked with xdftool (Vide + Vide.info).
  (3) **Serialised handler startup** (dos_lib.s, DOS_HSEM semaphore in low RAM $76C): the handler only sets
  dn_Task on receiving its startup packet (spec §13.3) and loading its segment takes a long time; two
  processes opening the same device without a task ("run copy x to pipe:a" then "type pipe:a") each launched an
  instance of L:Pipe-Handler — the writer and the reader did not see each other, `type` waited forever. The
  dn_Task = 0 path of the resolution takes the semaphore and re-reads dn_Task before starting. Race revealed by a
  mere shift of the boot timing (RT_ENDSKIP of workbench.task moved: the ROMTag scan skips 416 fewer bytes
  ); diagnosed by walking the exec lists in the FS-UAE debugger (4 PIPE processes -> 1 after the fix).
  Limit: a handler that, during its own startup, would start ANOTHER handler from another process
  would block (none in the known 1.3).
  (4) **"Please insert volume" requester** (dos_lib.s, `dos_volreq`, spec handlers-v34 §4.1): prefix unknown
  to the DosList, or known volume without a task (disk absent) -> AutoRequest "Please insert volume / <name> / in any
  drive", Retry / Cancel (DISKINSERTED counts as Retry); Retry restarts the resolution, Cancel returns 218. No
  requester for a plain task, if pr_WindowPtr = -1, or for "NIL:". Compared with the real KS 1.3 (black-box
  probe, `type foo:x` then click on Cancel): same text, same buttons, same sequel ("Can't open foo:x", "type failed
  returncode 20"). Differences: position of the window; no prior FLUSH to the file-handler (nothing pending on our
  side). Every dos requester (`vr_req`) draws its texts as 1.3 does (intuition-requesters-v34 §5.2.2, issue #48):
  pen 0 on BackPen 1, JAM2, body at (15, 5/15/25) and Retry/Cancel at (6, 3), so they stay readable in the palette
  of a program's own screen when pr_WindowPtr points at one of its windows (Defender of the Crown); probe
  `tests/reqpen_probe.sh` (variants a/s/b, `tests/reqpen_check.py`).
  (5) **Redirections only before the arguments** (shell.s, `sh_build_args`, spec §4.2): after the first
  argument (or quote), ">" and "<" are ordinary characters. Compared with the real 1.3: `echo "A" >ram:x`
  -> "Invalid argument to ECHO" on both sides. No ">>" in 1.3 (`>>x` = ">" to a name starting with
  ">").
  (6) **Error texts through C:FAULT** (bcpl.s, `rt_fault`, spec docs/analysis/fault-v34.md): global 104
  `fault(code)` loads C:FAULT without a requester (pr_WindowPtr = -1 while loading), sets pr_Result2 = code
  AFTER loading (C:Fault reads the code there and then only writes the text), launches it through runcommand (400 longs, without
  arguments, the caller's outputs) then unloads it; fallback "Error code <n>" if not found. The shell also uses it
  for "Unable to load X:". Compared with the real 1.3: `copy zzz to ram:` -> "Can't open zzz for input -
  object not found" on both sides; disk without C:Fault -> "Error code 121".
  (7) **System time at mount** (handler.s, `hnd_bootclock`, spec boot-clock-v34): at the first packet of the
  DF0: file-handler, the time takes the most recent of the root block's dates (root directory and disk) if it
  is still on the first day and earlier; never moved back. Compared with the real 1.3: `date` at boot displays the date
  of last modification of the disk on both sides ("<unset>" before). Redone at every mount since the
  disk change (below).
  (7b) **Disk change** (spec `docs/analysis/disk-change-v34.md`, 2026-10-27): the DF0: handler wakes up
  on a packet or on a 1 s timer tick (UNIT_VBLANK) and queries trackdisk (TD_CHANGESTATE, TD_CHANGENUM; trackdisk
  gives a probe step with the motor stopped when /CHNG is low). Ejection: volume detached (node removed from the DosList if it
  has neither a lock nor an open file — usage count in dol_unused, +$24 —, otherwise dl_Task := 0), IECLASS_DISKREMOVED.
  Insertion: block 0 ("DOS\0", otherwise the type as is / "BAD\0"), root block checked ("NDOS" otherwise), node with the
  same name and same creation date reactivated or created at the head of the list (DL_VOLUME, per handler since DF1: HC_VOLUME), bitmap forgotten, time set,
  IECLASS_DISKINSERTED (also for a non-DOS disk). A lock or a file of another volume is refused (218), the
  root without a disk too (226 / 225). ACTION_INHIBIT detaches without an event and remounts when lifted. Context of the
  handler in low RAM (HND_CTX, $7C0; since DF1: one context per handler, in tc_UserData); the volume node is no longer created by dos at boot. intuition broadcasts
  DISKINSERTED / DISKREMOVED to all windows that request them (it_diskbc). Workbench: one icon per mounted
  volume (table WBS_VOLS, 8 at most), "<volume>:Disk.info" otherwise a default icon drawn by hand, placement in
  96 px columns from the right; surveyed at startup, at the 5 s tick and on these IDCMPs; RAM DISK appears there.
  Requester "Please replace volume / <name> / in any drive" (2026-10-27, spec §2.4): the handler keeps in
  HND_REFVOL ($7C4) the volume of a refused lock or file (218); `dos_pktretry` (dos_lib.s), called by the
  two packet-sending paths (`dos_sendpkt` and the BCPL runtime's `sendpkt`), displays the system requester (Retry /
  Cancel, window pr_WindowPtr, nothing if -1 or for a plain task) if this volume is still absent; Retry or
  DISKINSERTED (the handler keeps ticking while the caller waits) resend the packet, Cancel returns 0 / 218.
  Proven under FS-UAE (dskchg LA probe, V11): ejection -> requester; reinsertion -> closed by itself, Examine = -1,
  IoErr 0, Lock("Workbench1.3:c") and Lock("DF0:") succeed; Cancel -> Examine = 0, IoErr 218.
  Known differences: no "DF0:NDOS" icon, a volume whose window is open still loses its icon on
  ejection if it has no lock; a Lock by the name of a known but absent volume gives "Please insert volume"
  (insert/replace split not settled by the spec).
  (7af) **Write-back as on 1.3** (2026-11-05, spec `rom-filesystem-v34.md` §7.4, §8.4, `boot-clock-v34.md` §5).
  `ofswrite.s`: the first change of a clean volume (`ow_wr` -> `ow_dirty`) reads the root into `OW_RB` and writes it
  with its bitmap flag at 0 and the disk date (longs 118-120) set, before anything else; `OW_DIRTY` is then set and a
  root written while it is set keeps flag 0 and that date. Headers and data blocks go to the device when written;
  the bitmap no longer does after each operation (no `ow_sync`). Every transfer sets `GEO_TICKS` to 3; the handler's
  1 s tick (`hnd_tick`) counts it down while the volume is modified and at 0 calls `ow_flush`: the dirty bitmap
  blocks, the root re-read and written with flag -1 and the disk date, CMD_UPDATE, TD_MOTOR off (io_Length 0) - 2-3 s
  after the last disk access. ACTION_FLUSH on a modified volume is held (`HC_FLUSHMSG`, one at a time) and returned
  as received after the write-back (`hnd_flushed`); otherwise at once. INHIBIT writes back first; an ejection drops a
  pending write-back (the disk is revalidated at its next mount, flag 0) and returns the held FLUSH. Root directory
  changes no longer touch the disk date (only the flag toggles do). Measured with `tests/writeback_probe.sh` on the
  production ROM (Workbench 1.3.3 C: from RAM: to a blank floppy / to a 10 MiB hardfile): 159.0 s -> 43.7 s and
  15.3 s -> 14.1 s; both images consistent afterwards (flag -1, bitmap = blocks in use, 66 files identical), the
  hardfile's root flag 0 in the middle of the copy. `tests/hdfs_probe.sh` (40 MiB) went from about 10 minutes to
  158 s.
  (7ae) **Disk validator: bitmap rebuilt at mount** (2026-11-05, specs `rom-filesystem-v34.md` §2.3, §8.4,
  `dos-lvo-partial-v34.md` §1.4, `disk-change-v34.md` §2.5; public OFS layout). On every mount of a DOS disk the
  handler reads TD_PROTSTATUS (also into `GEO_WPROT`), then `ow_mount` forgets the previous bitmap and loads this
  one (`ow_bmload`) before DISKINSERTED. A root whose bitmap flag is not -1, or a bitmap block with a bad checksum,
  goes to `dv_rebuild` (`diskvalidator.s`): every bit free, then the root, the bitmap blocks and their extension
  blocks, and every object reachable from the root: its header (checksum, type, own key, parent), for a file the data
  blocks its header and extension blocks list (OFS data blocks are not read) and the extension blocks. The walk keeps
  no stack (back up through the parent key, position in the parent from the hash of the name). A key outside the
  partition, a bad header or a key met twice shows "Error validating disk" / volume / "Key <n> out of range" (or
  "checksum error", "already used"), then "Disk structure corrupt" / "Use DISKDOCTOR to correct it" (`vr_req`,
  Retry / Cancel; Retry walks again): the volume stays not validated (writes 213, DiskInfo "validating" with no
  used/free figures). Rebuilt on a writable disk: the bitmap blocks then the root (flag -1, disk date longs 118-120)
  are written (`ow_writeback`) and CMD_UPDATE; on a write-protected disk the bitmap stays in memory and writes give
  214, not 213. Unlike 1.3 (a separate Validator process, `L:Disk-Validator` for the rebuild), the handler validates
  itself, so it answers no packet while a requester is up; the change count is read after the validation, so changes
  trackdisk saw while a requester was up do not validate the same disk again. Test: `tests/validate_probe.sh` (valid / wprot /
  corrupt).
  (7ad) **ROM file system on any block device: hard-disk OFS partitions** (2026-11-05, specs `rom-filesystem-v34.md`,
  `handlers-v34.md` §1.2-§1.3, `uae-hd-boot-v34.md` §4; public OFS layout). `handler.s` `hnd_open` opens fssm_Device /
  fssm_Unit / fssm_Flags of the DeviceNode whose dn_Task is the handler's port and fills the geometry `HC_GEO`
  (`ofs.i`: root, blocks, reserved, byte offset of the partition, I/O reply port `HC_IOPORT`) from the DosEnvec:
  blocks = (HighCyl - LowCyl + 1) x Surfaces x BlocksPerTrack, offset = LowCyl cylinders, root = (blocks - 1 +
  Reserved) / 2 (880 on DD); no FileSysStartupMsg = trackdisk unit 0, DD geometry; de_SizeBlock other than 128 or
  more than one sector per block: the device is not opened (the partition answers "no disk"). Every request goes
  through DoIO (`ofs_read_block`, `ow_io`, `hnd_tdcmd`), so a device that queues them (uaehf.device) works; disk
  change and write-protect queries a device rejects read as present / writable. Keys are valid in [Reserved,
  blocks) (`ofs_blk_valid`, `ow_keyok`). The write context keeps the whole bitmap (`OW_BMTAB`, one `BME_*` entry per
  bitmap block: key, dirty flag, block): keys from the root's 25 bm_pages then from the bitmap extension blocks (root
  long 104, 127 keys and a link each); `ow_scan` skips full longs and the search above the root starts at `OW_HINT`
  (every block below it in use: a nearly full region is crossed once, not per block); `ow_sync` writes the dirty bitmap blocks; DiskInfo
  counts the free bits over the partition (id_NumBlocks = blocks - reserved). dos (`bcpl_starthandler`): a DeviceNode
  with no dn_SegList, no dn_Handler and a FileSysStartupMsg gets a "File System" process (pri 10, `dos_handler`),
  dn_Task written under Forbid before it runs. Boot fixes found on the way (Amiberry's UAE board): `expansion.library`
  is made and added to LibList by its own rt_Init before the ConfigChain (a DiagPoint that opened it used to make
  ramlib initialise a second, empty expansion.library, so romboot found no board); InitCode and FindResident follow
  the bit-31 links of ResModules (the UAE DiagPoint inserts uae.resource that way); the boot's DF0:/DF1: nodes go in
  front of the DeviceNodes already listed (DH0 added by AddDosNode once dos.library exists) instead of replacing
  them. Tests: `tests/hdfs_probe.sh` (Workbench 1.3.3 commands on DH0: under Amiberry, then `tests/ofs_check.py`
  walks the hardfile and compares every bitmap block with the blocks in use), `tests/wbfs_probe.sh` (floppy
  session), `tests/fsuae_run.sh` (FS-UAE run waiting for a serial marker).
  (7ac) **Fast RAM kept across the insert-disk reboot in vAmiga** (2026-11-04): removed on 2026-11-09 with that
  reboot. A floppy inserted on the insert-disk screen now boots without a reset (strap retry, see "Strap retry"
  below), so the reset memo at `$480` is gone. The dead-end alert reboot still loses a board in vAmiga, as with the
  real 1.3.
  (7ab) **ramlib as on 1.3** (2026-11-04, spec `ramlib-v34.md`). `src/exec/ramlib.s`: `ram_loadmodule` (base name,
  ROM resident, LoadSeg in the caller's process, RomTag of the first hunk or first-hunk call, kept only if a node of
  the base name appears) with a chain of loads in progress at `RAM_LOADS` ($7D8, records on the loaders' stacks,
  waiters on SIGF_SINGLE); `ram_freeseg` frees the seglist returned by a Close/Expunge vector that points into RAM
  (CloseLibrary, CloseDevice, RemLibrary, RemDevice return it in D0); `ram_expungeall` runs RemLibrary/RemDevice on
  every unused node with a real Expunge vector when AllocMem fails (`RAM_LOWMEM` guards against recursion), then
  AllocMem retries once; a failed AllocMem in a process sets IoErr 103. Probe: `tests/ramlib_probe.sh`.
  (7aa) **Boot image in 16 colours, ByteRun1** (2026-11-04, user request: the ROM image was 222 KB, the kitten raw 60 KB
  of it). `mk_bootscreen.py` quantizes to 16 colours (4 planes) and packs the planes with ByteRun1 (IFF ILBM scheme,
  one stream, runs may cross rows): 39,073 bytes instead of 59,840; the production ROM goes from 225,564 to 204,820
  bytes, the chip bitplanes from 59,840 to 47,872 bytes. `gfx_display_init` unpacks into the chip planes, bounded by
  their size. Checked: the captured screen equals the reference PNG pixel for pixel except the 84 pixels of the
  mouse pointer. Makefile: empty rules for removed headers/binaries (`src/%.i src/%.raw src/%.br1`), so an old .d
  file naming `bootscreen.raw` does not stop the build.
  (7z) **dos LVO details and disk error requesters** (2026-11-04, spec `dos-lvo-partial-v34.md` §1.1, §1.4, §2.6,
  §2.14, §2.15; `rom-filesystem-v34.md` §2.3, §7.2). The packet LVOs (Lock, CreateDir, DeleteFile, Rename, DupLock,
  Info, ParentDir, SetComment, SetProtection) return D1 = D0. Info(0) goes to the caller's pr_FileSystemTask;
  ParentDir(0) leaves Result2 0; IsInteractive(0) reads the long at address 4 like 1.3. After a failed packet,
  `dos_errreq` (called by `dos_pktretry` for dos_sendpkt and BCPL sendpkt) opens dos's requester for the two cases
  seen on the real ROM: 214 "Volume / <name> / is write protected" after FINDOUTPUT, DELETE, CREATE_DIR,
  RENAME_OBJECT, RENAME_DISK, and 226 "No disk present / in unit n" (an inserted disk counts as Retry); Retry resends
  the packet, Cancel returns the failure; none for a plain task or pr_WindowPtr = -1. The volume and the unit come
  from the handler's new ACTION_CURRENT_VOLUME (Res1 = volume node of the drive or of an open file, Res2 = unit).
  Since the analysis track observed them on the real ROM (same day): 213 "Volume / <name> / is not validated" for the
  same packets as 214, and 225 "Not a DOS disk / in unit  n" for the same packets as 226; an inserted disk counts as
  Retry for 213, 225 and 226. Checked with `tests/fsgap_probe.sh` (42 checks, the 214 requester captured and answered
  Amiga-B) and `tests/fsnodisk_probe.sh` (cases nodisk 226, notdos 225, notval 213: with and without requester).
  (7y) **File system details: names, 212, root, chain order, write protection** (2026-11-04, spec
  `rom-filesystem-v34.md` §2.2, §2.3, §4.1, §6.2, §6.3, §7.1). Path components are truncated to 30 characters on lookup
  (`ofs_split`) and on creation (`ow_parent`); `ofs_name_to_block` and `ofs_stream_open` return their error in d1:
  205 not found, 212 for a path through a file or a directory opened as a file (LOCATE, FINDINPUT, FINDOUTPUT,
  DELETE, FINDUPDATE). DELETE of the root gives 205, SET_* of the root 212. fib_DirEntryType is 2 for any directory,
  the root included. `ow_link` appends a new entry at the end of its hash chain, so ExNext returns a slot in
  creation order. RENAME of a directory into itself gives 202. The handler reads TD_PROTSTATUS once per mounted disk
  (`HC_WPROT`); `hnd_modok` refuses FINDOUTPUT, DELETE, RENAME, CREATE_DIR, SET_* and RENAME_DISK with 213 (no valid
  bitmap, `ow_ready`) then 214 before any name is looked at; DISK_INFO/INFO report id_DiskState 80 on such a disk.
  READ/WRITE/SEEK refused by the volume check answer -1 (218), not 0. Checked with `tests/fsgap_probe.sh` (36
  checks; DF1: is a read-only image, the disk is not modified).
  (7x) **DF0: locks and conflicts, SET_DATE, RENAME_DISK, FLUSH** (2026-11-04, spec `rom-filesystem-v34.md` §3,
  §5.1, §6.1, §6.4, §6.5, §7.4). The handler keeps every FileLock it hands out in a list (`HC_LOCKS`, fl_Link chain,
  all volumes); `hnd_busy` applies §3.1 per object of the mounted volume (one exclusive lock or any number of shared
  ones, -1 = exclusive, any other mode shared) and answers 202. Open files hold a lock until END: FINDINPUT shared
  (`SS_LOCK`), FINDOUTPUT/FINDUPDATE exclusive (`WS_LOCK`); LOCATE, COPY_DIR (the copy of an exclusive lock
  conflicts), PARENT and CREATE_DIR go through `hnd_newlock`; FREE_LOCK of a lock not in the list gives 0/211.
  DELETE and the replacement of an object by FINDOUTPUT follow `ow_canremove` (202 locked, 222 delete bit, 216 not
  empty; an empty directory is replaced by the file); CREATE_DIR on an existing name keeps 203 (allowed by the spec).
  SET_PROTECT/SET_COMMENT/SET_DATE need exclusive access (202); SET_DATE copies the DateStamp at Arg4 (an APTR);
  a comment may have 80 characters, more gives 220. RENAME_DISK renames the root block and the volume node (210 for an
  empty name, more than 30 characters, ':' or '/'). FLUSH comes back as sent, before Res2 is cleared. Checked with
  `tests/fslock_probe.sh` (51 checks, volume name, comment and date read back from the disk image).
  (7w) **OFS write streams with a position, MODE_READWRITE, dos fixes** (2026-11-04, specs `rom-filesystem-v34.md`
  §5, `dos-lvo-partial-v34.md` §2.2/§2.6, `disk-full-write-v34.md` §3.1). A write state (`ofswrite.s`, `WS_*`) keeps a
  position in [0, size]: block index = position / 488 (every block but the last is full), tables in groups (0 = the
  header's, g = the g-th extension, found by following the chain and kept in XBUF), one data block in DBUF written
  when DBUF moves or at END. WRITE replaces bytes inside the file and appends at its end; READ and SEEK work on a write
  handle (Res1 = old position, outside [0, size] -1/219, END keeps the highest size); a write that does not fit returns
  -1/221 with position and size unchanged, its blocks stay in the file. FINDUPDATE opens an existing file in place
  (header read back, nothing written unless modified) and no longer creates a missing one (205); a directory gives 212.
  `ow_alloc` reloads the bitmap (a disk change or an inhibit forgets it) and `ow_sync` never writes a forgotten bitmap
  (it went to block 0); END of a write handle whose volume is no longer in the drive frees it without writing (Res1
  -1). dos: Info keeps the caller's D2, Seek on NIL: returns 0 without a packet, ERROR_SEEK_ERROR is 219 (was 303).
  Checked with `tests/fsrw_probe.sh` (44 checks, disk read back with xdftool, bitmap matches the referenced blocks)
  and `tests/diskfull.s` (vectors A-E of the spec, then the "is full" requester).
  (7v) **console.device window units: the full CSI set** (2026-11-04, spec `console-keymap-v34.md` §3, §4). The
  parser follows the §3.2 automaton: ESC and ESC intermediates, ESC Fe as its C1 byte, CSI with 24 parameters (absent
  = -5, `<=>?` = -1..-4 counted negatively, `:` ignored), intermediates, and abandon with the byte read again
  (CU_AGAIN). Sequences: CUU/CUD/CUF/CUB/CNL/CPL with the ASM/AWM rules, CUP, CHT/CBT and HT/HTS/CTC/TBC on the
  cu_TabStops list, ED/EL, IL/DL, ICH/DCH, SU/SD, SM/RM (cu_Modes LNM/ASM/AWM, default 00 00 70), the whole SGR table
  (bold/italic/underline as soft styles, 2 = pen 2, 7 = INVERSVID, 8 = Mask 0, pens, 0 = reset), DSR 6n, page/line
  length t/u, origins x/y, raw-event flags {/}, cursor SP p, bounds report q, BEL (DisplayBeep), SO/SI, VT, IND,
  NEL, RI, ESC c. Cells take the window font (TxWidth + TxSpacing, TxHeight, baseline), origins 0 in a GIMMEZEROZERO
  window; the clearing colour is BPen, or 0 in inverse video. The input handler turns events of the requested
  classes into raw reports (CSI class;subclass;code;qualifier;x;y;seconds;microseconds |), truncated byte by byte
  when the buffer is full. Checked with `tests/con_probe.s` on our ROM (`CON_ROM=build/kick13-prod.rom
  tests/con_probe.sh`): positions of the §8 vectors, modes `08 00 00` / `06 00 78`, reports; Ed 1.14 edits its file.
  Kept: the lazy automatic wrap (the cursor waits beyond XMax), the lenient `CSI q` without SPACE (Ed), the ConUnit
  copy of the RastPort state (cu_Mask..cu_TxSpacing) is not maintained.
  (7u) **Screen font, BarHeight, IntuiTextLength** (2026-11-04, spec `intuition-screens-v34.md` §1.2, §2.5).
  OpenScreen (`sc_font`) opens NewScreen.Font, else intuition's default TextAttr (IB_TATTR), from graphics.library,
  falls back to the default one when it cannot, sets it with its soft style in the screen's RastPort and the bar
  layer's, points Screen.Font at the chosen TextAttr and sets BarHeight = 2 x BarVBorder + its ta_YSize (10 for
  topaz 8, 11 for topaz 9; it was a fixed 9). The bar layer covers lines 0..BarHeight, the bar fill and the menu bar
  0..BarHeight-1, the menu boxes start at BarHeight, the title baseline comes from the font. IntuiTextLength measures
  the text with TextLength in its ITextFont (or the default font) instead of 8 pixels per character. The initial
  CLI now assigns DEVS: and reads devs:system-configuration before opening its console, so the Workbench screen
  opens in the Preferences font (topaz 8 on the WB 1.3 disk: BarHeight 10) as on 1.3; the Workbench backdrop window
  then starts at BarHeight + 1 = 11. Test: `tests/scrfont_probe.s` (topaz 8 -> 10, topaz 9 -> 11, unknown font ->
  default TextAttr, IntuiTextLength("Hello") = 40).
  (7t) **System clock on the CIA-A TOD, real frame rate** (2026-11-04, spec `timer-v34.md` §1.3, §3, §4). At
  init, timer.device measures the mains frequency under Disable: CIA-A timer B counts down from $FFFF between two TOD
  ticks; 13090 E ticks or more is 50 Hz, otherwise 60 (no tick for 32768 E ticks: recoverable alert $15000002,
  60 Hz). That sets TIMER_TODHZ/TIMER_TODUS and ExecBase PowerSupplyFrequency. The system time is the base
  (TIMER_SYSSECS/SYSMICRO) + the TOD converted at that rate + a uniqueness counter that grows by 1 us per read, so
  reads stay strictly increasing; it used to count VBlanks at a fixed 50 Hz. TR_SETSYSTIME sets the base and zeroes
  the TOD and the counter. The VBlank server folds the TOD into the base once it reaches 65536 ticks. UNIT_VBLANK
  deadlines use P = round(1000000 / VBlankFrequency): 16667 us in NTSC. The feeder's frame conversions and
  intuition's message clock (`it_now`) use the same rate. Test: `tests/systime_probe.s` (PAL 50/50 and NTSC 60/60,
  +1 us between two reads, exact read after SETSYSTIME, a 2 s VBLANK request = 2.00002 s).
  (7s) **WaitTOF on TOF_WaitQ, graphics VBlank server, event-driven input task** (2026-11-04, spec
  `graphics-display-v34.md` §7.2/§7.4). WaitTOF puts a node naming the task (on its stack) into GfxBase TOF_WaitQ
  (offset 192, a NewList at init) under Disable and Waits for SIGF_SINGLE; it used to spin on VBeamPos. The VBlank
  server (pri 10) clears gb_VBlank, reloads COP2LC, restarts CIA-B's TOD from the current line (CRB alarm bit
  cleared for the writes, left set, as 1.3 does) and signals every waiting task. Measured with
  `tests/waittof_probe.s`: 50 WaitTOFs = 50 DateStamp ticks, CIA-B TOD = beam line. The first version returned at
  lines $21-$53 instead of 1.3's $0C: the keyboard feeder (our input.device task, pri 20) polled the keyboard ring
  with a one-frame timer request, so it ran before any priority-0 task on every frame. It now sleeps until a
  keystroke (the keyboard interrupt signals FEED_KTASK with FEED_KMASK) or its next deadline (IECLASS_TIMER every 5
  frames, or the key repeat): WaitTOF returns from line $12 on most frames. The VERTB chain itself still ends near
  line $13 (gameport ~6 lines, timer + trackdisk ~9 lines), above 1.3's figure.
  (7r) **trackdisk read errors, retries, ETD commands** (2026-11-04, specs `trackdisk-write-v34.md` §5.2/§5.6,
  `trackdisk-raw-changeint-v34.md` §1). `td_decode_track` also returns a read code in A1: 0 for 11 good sectors,
  otherwise the worst defect seen (25 data checksum, 24 header checksum, 23 format byte or sector number), 26 when
  the missing sectors left no trace, 21 when no sector mark was found. `td_fill` rereads an incomplete track up
  to 10 times, forcing a recalibration before the 4th and the 8th retry, and returns the code of the last read
  (23 when the sectors carry another track). CMD_READ and CMD_WRITE put that code in io_Error instead of 20; a
  request beyond the disk gives -4 like a misaligned one; no floppy gives 29 at once, after one probe step
  (`td_require`) so that a floppy inserted since is still counted; no memory for the track cache gives 31.
  BeginIO dispatches on the low byte of io_Command; with bit 15 set (ETD_*), a queued command whose iotd_Count is
  older than the unit's change counter fails with 29 (the immediate commands never check it). Labels of ETD
  reads/writes are not handled. Tests: `tests/td_decode_test.py` (unicorn: 99 good tracks, plus damaged tracks for
  codes 21/24/25/26), `tests/tdcode_probe.s` (-4, 29 for an old count, 0 for a current one, 29 without a floppy).
  (7q) **Warm reset: KickMem, KickTag, CoolCapture** (2026-11-03, spec `coldstart-hardware-v34.md` §5). The
  ColdCapture block records the ExecBase that passed the first three checks (even, ChkBase, word sum) in d6 before
  it clears and calls the vector, and pushes it for phase 3. There, once `slow_probe` has chosen where ExecBase goes,
  the warm path applies when that old ExecBase sits at the same address, reads 34.2 at `+$14`, has
  `$40000 <= MaxLocMem <= $80000` and `MaxExtMem` = 0 or `$C40000..$DC0000` on a 256 KB boundary: KickMemPtr,
  KickTagPtr, KickCheckSum, CoolCapture and WarmCapture are pushed and written back after the zero-fill (ChkSum then
  covers them); anything else is the cold path, as on 1.3 (1 MB of chip = always cold). `slow_probe` now restores the
  words it probes, so the slow RAM, ExecBase included, comes back intact. `kick_reserve` (`resident.s`) runs right
  after `add_slow_memory`, the earliest point where all the RAM is listed and before the boot allocations that could
  land on the modules: SumKickData must equal KickCheckSum, then each MemEntry is reserved with AllocAbs, and the
  KickTag table is handed to `build_reslist` only if all of them succeed. `build_reslist` follows the table (bit 31 =
  link, 0 = end), replaces a resident of the same name when the tag's version is higher, or equal with a priority at
  least as high, and appends the others before the priority sort. CoolCapture is called with A6 = ExecBase after the
  LED, just before `InitCode(RTF_COLDSTART)`, in supervisor mode (1.3 calls it in user mode with multitasking
  running; ours has no tasks yet at that point). WarmCapture is kept but never called: on 1.3 it follows an
  InitCode that does not return. Test: `tests/kicktag_test.s` (a KickTag of its own, a KickTag named
  "keymap.resource" at version 1 that must lose, a link entry, CoolCapture; an IPC RESET under Amiberry; the
  routines also count their calls in memory, because Amiberry stops draining the serial port after a reset).
  Soft-kick (RAMKICK): the Kickstart in ROM clears our ColdCapture before calling it but leaves ChkSum as it was, so
  the image adds the cleared vector (its own `coldstart`) back into the word sum when ColdCapture reads 0; KickTags
  and CoolCapture then survive a reset of a soft-kicked machine too. A program that overwrites the slow RAM
  (Spaceballs "State of the Art") or clears `$4` (Kefrens "Desert Dream") still sends a reset back to the
  Kickstart in ROM: it validates ExecBase before our image gets control.
  (7p) **gameport units 0/1 and exec raw serial** (2026-11-02). gameport.device implements both units and the
  commands of spec `gameport-v34.md`: GPD_READEVENT queue, 8-slot event ring (7 usable), trigger
  (keys/timeout/deltas), ASK/SETCTYPE (mouse, relative and absolute joystick), ASK/SETTRIGGER, CMD_CLEAR/STOP/
  START/FLUSH/RESET, AbortIO; `gp_unit_frame` samples each unit in the VERTB server (JOYxDAT, CIA-A PRA bits 6/7,
  POTGOR) and the server writes POTGO with the pot bits of both units. Unit 0 is set as input.device leaves it on
  1.3 (mouse, trigger {3,0,1,1}); the mouse still reaches input.device through IND_WRITEEVENT. Our AllocPotBits
  returns the DATxx bits only, so gameport adds their OUTxx partners to the WritePotgo mask. Proven under Amiberry
  with a probe program (startup-sequence, unit 1): ABSJOYSTICK gives {+1,0} / {0,0} / {0,-1}, fire `$68`/`$E8`
  with qualifier `$4000`; RELJOYSTICK one event per frame with X = -1 and qualifier `$8000`. exec raw serial
  follows custom-chips §4.3 (SERPER 372 from RawIOInit at coldstart, 7-bit RawMayGetChar, Ctrl-S/DEL in
  RawPutChar; Debug still empty). Found on the way: a bootblock that blocks in DoIO hangs on our ROM, because the
  strap runs before the scheduler starts (not fixed).
  (7o) **SCREENBEHIND** (2026-11-02). `OpenScreen` links a screen whose type has `$0080` at the tail of the screen
  list and leaves ActiveScreen alone (spec `intuition-screens-v34.md` §2.1 step 21, checked on the real ROM with
  SimCity in `intuition-screenbehind-v34.md`); it was always put at the front. SimCity opens its title screen that
  way, draws it plane by plane and sets its palette, then calls ScreenToFront: the user saw the picture being drawn
  in three wrong colour stages. Now the Workbench stays up and the finished title appears in one frame (~26 s after
  the double-click, as on 1.3).
  (7n) **Chip RAM sized up to 2 MB** (2026-11-02). `init_memory` sizes the chip RAM as 1.3 does (spec
  `coldstart-hardware-v34.md` §2: a long at each 4 KB boundary, sentinel at `$0` to catch the mirror), from 512 KB
  up to 2 MB, and sets `MaxLocMem` and the chip MemHeader from it; it used to stop at a fixed 512 KB. Found with
  Caesar on vAmigaWeb (2 MB chip + 2 MB fast): `csr.exe` failed with error 103 (no free store). Proven under
  Amiberry, chip 2048 KB ECS without fast: `MaxLocMem` = 2 MB and Caesar loads; 512 KB configs unchanged.
  (7m) **ColdCapture, ExecBase ChkSum, soft-kick disk** (2026-11-02). `coldstart` now honours the ColdCapture of
  an ExecBase that survived the reset (spec `coldstart-hardware-v34.md` §5.1: `*(4)` even, ChkBase, word sum of
  `+$22..+$52` = `$FFFF`; the vector is cleared, then called with SR `$2700`, A6 = ExecBase, return address in A5),
  right after the overlay is lifted. `boot.s` computes `ChkSum` once the fields `+$22..+$4E` are final (after
  `add_slow_memory`). The RAMKICK image (build pipeline, step 3) relies on it to survive a reset, on the Kickstart
  in ROM and on ours. Proven under Amiberry with our production ROM as host: the disk loads the image ("(RAM)" serial
  marker, 512 KB of slow RAM seen, shell), a reset jumps from the ROM's ColdCapture code to the image's `coldstart`
  (fetch watch) and the image boots again; with no slow RAM the disk boots normally. Then: the image shows the kitten
  insert-disk screen; ejecting the disk and inserting Lemmings reboots into the image and the FAIRLIGHT intro runs.
  (7l) **Pointer colour** (2026-11-02). Our default pointer (`ptr_image`, drawn for the project) was compared with
  the original by an analysis agent (`intuition-prefs-v34.md` §4.2): a different arrow, 80 pixels out of 256 differ.
  Its fill (colour 17, `pf_defaults` in `prefs.s`) is now dark purple ($517) instead of red, a deliberate difference
  listed in the README. A Workbench disk still loads the pointer and colours of its `devs:system-configuration`.
  (7k) **The Workbench 1.2 disk boots to its desktop** (2026-11-01, after issue #10). Its startup-sequence stopped at
  the 1.2 commands, which are BCPL and stricter than the 1.3 ones.
  - BCPL `rdargs`: an empty template is one positional key, like an empty name between commas (spec
    `bcpl-runtime-v34.md` §5.4). The 1.2 `Echo` reads its text with `rdargs("")` and reported "Invalid argument".
  - Initial shell: `s/startup-sequence` is opened as cli_CurrentInput and run by `sh_runscript`, the loop already
    used for Execute scripts, instead of a private 2 KB buffer. The 1.2 `If` refuses to run when CurrentInput equals
    StandardInput ("IF only valid within command files"), and a false `If` or a `Skip` reads the lines to jump over
    from that stream. Scripts go through `sh_dispatch_line`, so the builtins stay available to them.
  - Command lookup (`sh_exec_cmd`): current directory, then each entry of cli_CommandDir (Path ADD), then C:. The
    path entry stays the current directory until LoadSeg, then the CLI's one is restored. `SetMap`, in SYS:System,
    was not found before.
  - The command's stack (`cli_DefaultStack` + `RC_STKEXTRA` + 4 bytes) is allocated **before** LoadSeg, freed after
    the command and before UnLoadSeg (2026-11-16, issue #43). 1.3 allocates its 4,008-byte stack after LoadSeg, and
    first fit puts it in a low hole (`docs/analysis/dos-memory-v34.md` §4.6); ours, 2 KB larger, found no such hole
    and landed right above the last hunks, so Bubble and Squeak (1 MB chip only) could not merge the hunks it frees
    with the top of chip RAM and printed "Insufficient Memory". Deviation kept on purpose: placement only, nothing a
    program can observe through the API. `runcommand` (BCPL global 121) still allocates after the load.
  - The builtin `echo` gives way to the disk's `C:Echo` when there is one (quotes and `*N` handled by the real
    command); it remains for disks without C: (harness ADFs). Deviation: `rcli_rdline` also ends a line at CR, as
    the harness scripts are CR-terminated.
  - Proven under FS-UAE: the Workbench 1.2 desktop comes up by itself, the issue #10 scenario (Demos drawer, Lines
    started from its icon and resized) runs without Guru; Workbench 1.3.3 still boots to its desktop.
  (7j) **Window resizing: simple layers, real SuperBitMaps** (GitHub issue #10, 2026-11-01; specs
  `layers-v34.md` §4-§6 and §10.1, `intuition-gzz-v34.md` §2.5, completed by `tests/resize_probe.s` on the real ROM).
  Reported with the Workbench 1.2 disk: resizing the Lines demo gave a Guru #5, resizing Clock left old dials.
  - graphics `dr_rect`: the high word of d6 (bytes per plane of a multicolour pattern) is only used with a pattern.
    Draw, SetRast and ClearEOL pass no pattern but left anything there, so a null pattern pointer was advanced
    between planes and the next plane was filled from a bogus odd address (address error in Lines at launch).
    Regression of the multicolour RectFill (7g).
  - layers, simple layers: MoveLayer and SizeLayer damage the whole layer (SizeLayer empties the DamageList
    first) and clear its visible parts. The 1.3 ROM keeps nothing of a resized simple layer and only thin strips
    of a moved one; we clear everything. Clock, which does not erase its background, now redraws on a blank window.
  - layers, LAYERSUPER with a SuperBitMap: 4 SuperClipRects (one block, `SuperSaveClipRects`) cover the SuperBitMap
    outside the window, rebuilt at creation and after Move/Size/ScrollLayer. Deviation: their bounds are absolute,
    like the other ClipRects, so graphics can filter every ClipRect the same way; `cr_lobs` = the layer marks them.
    SizeLayer, MoveLayer and ScrollLayer save the layer into the SuperBitMap first (SyncSBitMap) and show it again
    afterwards (CopySBitMap); such a layer is never damaged. ScrollLayer changes Scroll_X/Y (also without a
    SuperBitMap). SyncSBitMap/CopySBitMap are graphics LVO -444/-450 (code in `layers.s`).
  - graphics: the drawing offset is bounds - Scroll. The write loops (span, rect, line, text cell, BltTemplate,
    BltBitMapRastPort) go on with the SuperClipRects after the layer's list (`dr_next`); `dr_crset` points such a
    piece at the SuperBitMap. ClipBlit's source side, ScrollRaster and ReadPixel stay on the window. `dr_line`
    stops walking a segment once it leaves the current ClipRect again (x and y are monotonic, so the points
    inside form one run); `tests/drawcheck.s` gives the same fingerprints as before.
  - The boot self-test of layers expected a resized simple layer to keep its contents; it now expects 0.
  - intuition: the interior layer of a GIMMEZEROZERO | SUPER_BITMAP window gets NewWindow.BitMap as SuperBitMap
    (it had none, so Lines read `Layer->SuperBitMap->Rows` from low memory and divided by 0).
  - Proven under FS-UAE with the Workbench 1.2 disk, programs started from the shell: Lines shrunk to its minimum
    and enlarged without Guru, contents back from the SuperBitMap; Clock enlarged three times then shrunk, no old
    dial left after enlarging.
  - Corrected since: 1.3 does end every SizeWindow() with a NEWSIZE, sent to the active window
    (intuition-windows-v34 §0 point 7, §5 and §10 point 8; the earlier probe Q4 reading was wrong); we send it too. Still open: after a shrink, Clock may leave a
    sliver drawn with its old size before it handles NEWSIZE. Lines draws about 37 lines/s with our CPU line
    drawing into its 1008 x 512 SuperBitMap, so its small window changes much less often than on the 1.3 ROM
    (frozen for ~16 s there too, then bursts every few seconds). A non-GZZ SUPER_BITMAP window's frame is not put
    into the SuperBitMap as the 1.3 ROM does (probe Q6). The Workbench 1.2 disk did not reach its desktop: see (7k).
  (7i) **Memory usage and race fixes** (2026-10-30).
  - Memory: an idle English Workbench 1.3.3 leaves 24,896 bytes less free than 1.3 on an A500 with 512 KB chip +
    512 KB slow and an empty DF1 (836,152 against 861,048), 42,752 with DF0 only (measured 2026-11-05 against
    `docs/analysis/memory-budget-v34.md`, same Amiberry configuration; 840,536 since the keyboard feeder runs in the
    intuition input task, see (28)). Stage, category and caller breakdown, and
    the ranked reduction candidates, in `docs/MEMORY-USAGE.md`, measured with `MEMTRACK`. Each entry now records the `AllocMem` caller, so an entry is
    12 bytes. The trackdisk track cache (45 KB, 22 KB since the 4-slot change of 2026-11-06, and since 2026-11-16 2 slots (`TD_NSLOW`) when the only fast memory is the A500 slow RAM, which programs count, 1 slot without fast memory) and the 4 KB intuition input task are deliberate; the cache is given back
    when an `AllocMem` fails (`td_lowmem`, called before the expunge and the retry, 2026-11-05). The console
    self-test #3a in `boot.s` left a 10 KB chip bitmap allocated; it now frees `CONB_BITMAP` and resets the
    cursor.
  - Flood (`area.s`) holds the layer lock for the whole fill. Before, it read the layer bounds without the lock,
    the same family as the `dr_ctx` race. The exec semaphore is re-entrant, so the drawing calls Flood makes
    still work.
  - `conhandler.s`: a READ answered with EOF (no timer state) fell into the new DISK_INFO code. That code then
    wrote an InfoData at ARG1 and returned DOSTRUE. It now replies directly.
  - Race audit of `src/`. A separate read-only agent ranked 12 suspects; these fixes followed:
    - trackdisk: BeginIO runs in the caller's task and the drive state is global. Before, the DF0: handler's
      1 s TD_CHANGESTATE could deselect the drive in the middle of another task's DMA, and a second CMD_READ
      took over TD_DMATASK so the first waiter was never woken. The device semaphore of the DF1 work (PR #9, held
      for the whole BeginIO) closes this; the low-RAM semaphore first written for it was dropped at the merge.
    - input.device and gameport.device reply to requests without IOF_QUICK. Before, SendIO + WaitIO hung. Every
      BeginIO call on input inside the ROM now sets IOF_QUICK: feeder, gameport VBlank, console, Preferences and
      the boot self-tests.
    - Intuition event ring (`it_push`): the head is read, the slot written and the head published with
      interrupts off. Its producers are the feeder (now run by the input task itself), the DF0: handler and the
      VBlank mouse path.
    - DosList: `dos_resolve` and `dos_fullreq` walk it under Forbid. The DF0: handler frees an ejected volume's
      node, and FreeMem overwrites DN_NEXT.
    - console input handler: the active unit's KeyMap is copied with interrupts off before conversion. A CON:
      handler can close the unit in between.
    - IntuiMessage pool (`wn_post`, `wn_refreshmsg`): finding a free slot and claiming it now happen under
      Forbid. Both the input task and the application post to the same pool.
    - CloseWindow first waits until no drag or menu is in progress on the window. Then, under Forbid, it takes
      the window out of its layers and the window list and clears the active-window and pressed-gadget
      references. The input task checks with `it_alive` after each call that can block (it_setactive's veil,
      wn_scrtitle, CreateUpfrontLayer for the menu bar). `mn_end` clears IB_MENUWIN only after its MENUPICK.
    - Second round (same day): the remaining suspects.
      - ClipBlit takes both layer locks first (`cb_lock2`): front to back when they share a Layer_Info, as
        LockLayers does, otherwise by address. Before, it held the source lock while BltBitMapRastPort took the
        destination one, so two copies in opposite directions could deadlock.
      - ScrollRaster takes the blitter only if it is free (AttemptSemaphore on gb_BlitSem), otherwise it copies
        with the CPU. A program holding the blitter no longer stalls a scroll that holds a layer lock.
      - `dos_waitreply` (process.s) waits for our own message on the process port. Other messages (replied
        IORequests of a BCPL handler, packets) are put back in order, with their type. It is used by
        dos_sendpkt, the BCPL global sendpkt and the startup of BCPL handlers (which used to drop them).
      - Boot CLI console handler: while a READ waits for its line, WRITE packets (output of `run` jobs) are
        served at once (`con_side`, `con_dowrite`); other packets are put aside and requeued when the READ ends.
    - Still open: GELs release the layer lock between saving and restoring the background (cosmetic).

  - Ed 1.14 (GitHub issue #6: window opened, then hung). Four causes:
    - console.device: `CSI q` / `CSI 0 SPACE q` (Window Status Request) is answered with the Window Bounds Report
      `CSI 1;1;<lines>;<columns> SPACE r` in the read stream (console.doc). Ed waits for it twice (lines, then
      columns), so it hung. The read ring now has two producers, so `con_push` adds bytes with interrupts off.
      `cu_report` finds the console base through the new private `CU_BASE` field.
    - BCPL runtime: writef, writes, writen, writet and newline send their characters through global 56 (wrch)
      when a program has replaced it (`wf_flush`, `WF_WRCH`), as BCPL output does. Ed points wrch at its own screen
      buffer around its `writef("*E[%N;%NH")` cursor positioning. Before, those sequences went to the current
      output stream instead, and every line was drawn on row 1. `rt_fault`, called from assembly, keeps direct
      output (`WFRAW`).
    - console.device: `CSI n @` and `CSI n P` shift the rest of the line right or left, with ScrollRaster.
    - graphics: ScrollRaster now handles dx (`sr_horiz`, before the vertical pass). The kept part is copied with
      ClipBlit within the RastPort, by slices of |dx| columns from the right when shifting right, because
      BltBitMapRastPort copies forward even when source and destination overlap. The freed columns are filled
      with pen B. Deviation: a source hidden without backup is not reported as damage by this pass.
    - conwin: ACTION_WAIT_CHAR waits up to its delay (Arg1, microseconds). It answers TRUE as soon as a character
      is deliverable, FALSE when the delay (timer.device VBLANK, opened on first use, replied on the console read
      port) runs out, and at once for a delay of 0. Ed asks it after `$9B` to tell a lone CSI from a sequence.
    - The feeder's "FEEDER OK" self-test read the console once and took a byte of the first key typed after boot,
      such as the 'B' of cursor-down. It is now dev-ROM only.

  - Workbench icon selection (GitHub issue #7): a selected icon was always inverted (COMPLEMENT). `wb_invert` now
    follows the highlighting mode of `do_Gadget.Flags` (RKM, Workbench icons). With GADGHIMAGE and a SelectRender,
    it draws the alternate image (open drawer, open trashcan) over the cleared rectangle, and the normal image again
    on deselection. Other modes keep the inversion. The callers update WBS_SELW/WBS_SELI first, so `wb_invert`
    draws the current state. Proven under FS-UAE with the Workbench 1.3.3 boot disk: the selected "Empty" drawer
    shows its open drawer, and a click elsewhere restores it.

  (7h) **Real keymaps and SetMap: the German Workbench 1.3.3 boots** (2026-10-30; specs `console-keymap-v34.md`,
  `setmap-13.md`). Reported by a user: the German WB 1.3.3 disk hung in `SYS:System/SetMap d`.
  - keymap.resource now has the V34 layout (§1.1): Node, kr_List with one built-in KeyMapNode ("usa", or "f" in the
    AZERTY build), no function vectors. SetMap walks kr_List with FindName and AddHeads the loaded node; our old
    library-style base had no list there.
  - Keymaps are real `struct KeyMap`s (`tests/mk_keymaps.py` -> `keymapdata.s`, hand-authored US and AZERTY:
    VANILLA printable keys, CSI strings for cursor keys, F1-F10, Help and Shift-Tab, Ctrl-Return = LF).
  - `km_conv` (`src/exec/keymap.s`) converts one RAWKEY through any KeyMap per §5.2: repeat filter, NOP, KCF_DOWNUP,
    Shift / Caps (Capsable) / Alt / Ctrl, VANILLA with the Ctrl rule, byte arrays, KCF_STRING, KCF_DEAD with
    modifiable keys and double dead keys (previous keys from ie_X / ie_Y). `kbd_cook` is now a one-byte wrapper over
    the current default KeyMap (KM_DEFKM).
  - console.device: default keymap copied from the resource's first node, each unit gets a copy (cu_KeyMapStruct);
    CD_ASKKEYMAP / CD_SETKEYMAP / CD_ASKDEFAULTKEYMAP / CD_SETDEFAULTKEYMAP (length 32, else -4); RawKeyConvert walks
    the whole chain with the given or default keymap; the input handler converts with the active unit's keymap and
    pushes the whole sequence or nothing; CloseDevice ignores io_Unit = -1 (SetMap restores it before closing).
  - console.device standard commands on an open unit (spec console-keymap §2.4, 2026-11-04): CMD_CLEAR empties the
    input buffer, CMD_STOP holds the unit's CMD_READs (a per-unit flag, `CU_STOP` or `CONB_STOP` for the unit without
    window; writes go on), CMD_START serves the held read, CMD_FLUSH returns the unit's queued reads with
    IOERR_ABORTED, CMD_RESET = STOP + FLUSH + START. io_Error = 0 for all five (1.3 leaves the caller's D0 there), and
    CMD_CLEAR replies like the others (1.3 never returns it). Probe: `tests/concmd_probe.sh` (window unit, PA_IGNORE
    reply port, reports from CSI 6n).
  - Gadget lists (spec intuition-gadgets-v34, 2026-11-04): OpenWindow links real system Gadgets at the head of
    Window.FirstGadget (front depth, back depth, sizing, close, drag, 1.3 boxes from intuition-frame §5.2, in the
    private window block `WDX_SYSGAD`), so AddGadget/AddGList positions count them as on 1.3. They have no imagery:
    `wn_sysgads` still draws the pictograms, the frame code takes their clicks, and the gadget walkers skip
    SYSGADGET entries. RemoveGadget/RemoveGList keep the NextGadget of the last removed gadget and return $0000FFFF
    when not found; RefreshGList with a count <= 0 draws to the end and redraws the pictograms when the range holds
    a system gadget. `tests/glist_probe.sh` gives the same output on our ROM and on 1.3.
    The frame only draws and answers the system gadgets still in the list (`wn_sysin`): a click on a removed one
    falls to the drag bar, as on 1.3. Requester gadgets: AddGList inserts a REQGADGET chain into the Requester
    argument's list; RemoveGList finds the displayed requester that holds the gadget ($0000FFFF once it is down);
    a refresh draws a requester gadget only while its requester is up and not PREDRAWN, and a count of -2
    (RefreshGadgets, OnGadget, OffGadget) redraws the whole requester list. A PREDRAWN requester shows its ImageBMap
    only. `tests/reqg_probe.sh` gives the same output on our ROM and on 1.3.
  - Text gadgets (spec intuition-strgad-v34, 2026-11-04): ActivateGadget succeeds only for a STRGADGET of the active
    window with the requester argument equal to FirstRequest and nothing else going on (no gadget held or edited,
    no menu), disabled gadgets included, and never activates the window; while a gadget is edited it is SELECTED
    and ActivateWindow / OpenWindow ACTIVATE are dropped. Editing inserts any single byte (control and Latin-1
    characters too); LONGINT accepts a sign only at the start and digits only while the value converts, recomputes
    LongInt after each edit, and DisplayBeep answers refusals and a full buffer. The GADGETUP carries the key's
    qualifier (the feeder now sets IEQUALIFIER_NUMERICPAD on keypad keys, from keyboard.device's `kd_numpad`).
    Measurements use the screen's font; GADGHNONE draws no cursor. `tests/strg_probe.sh` (typed keys) matches 1.3
    except the 1.3 activation being deferred to the next input event (ours is immediate) and the font width.
  - End of a BCPL process (issue #22, 2026-11-04): `rt_endproc`, reached by endtask (global 34) and by the return
    of start(), freevecs the process's segarray (pr_SegList, always a getvec block for createproc processes) and then
    RemTask(0) (bcpl-runtime §13.7.3). The GV is left alone: it is the parent's, dn_GlobalVec, or an AllocMem block.
  - Intuition rendering (spec intuition-render-v34, 2026-11-04): `it_rpsave`/`it_rprest` (menus.s) save the font
    fields, pens, mode, Mask and Layer of a RastPort and restore them, the pens through SetAPen/SetBPen/SetDrMd;
    DrawBorder, PrintIText (around each ITextFont and at the end) and the window title (`wn_titlebar_nc`, which
    switches the frame RastPort to the screen's font for the title) use them.
    Since 2026-11-13, `wn_titlebar_nc`, `wn_veil` and `wn_sysgads_nc` also keep the whole frame RastPort state
    around their drawing (`wn_rpkeep`/`wn_rpback`, a 20-byte buffer on the stack): outside GIMMEZEROZERO that
    RastPort is the application's own, and RefreshGList over the system gadgets used to leave it in JAM1 with the
    pictogram pen. KindWords sets JAM2 once at start and drew its page over the old picture after a scroll.
  - Regions (spec graphics-regions-v34, 2026-11-04): the public functions of `regions.s` work on absolute nodes
    (rg_toabs) and finish with rg_rel (relative to bounds.MinX/MinY, Prev rebuilt, first Prev = region + 8) or
    rg_norm (1.3 normalisation). OrRectRegion/XorRectRegion cut through a pending list (rg_cut, rg_bands in the
    order left, right, top, bottom); ClearRectRegion and AndRegionRegion are built from the other calls as 1.3 does.
    The rl_* engine used by layers is separate and unchanged.
  - Horizontal display position (issue #23, 2026-11-04): MakeVPort computes x' = vp.DxOffset (halved in HIRES) +
    View.DxOffset - $81 and moves DIWSTRT/DIWSTOP by x', DDFSTRT/DDFSTOP by (x' >> 1) rounded to the fetch unit and
    BPLCON1 by the rest; a fine scroll that wraps gives back the RasInfo scroll's extra word. The pointer sprite
    (MoveSprite + View.DxOffset) and the playfield move together when the Preferences ViewXOffset is not 0. Since
    2026-11-10 the whole window comes from `mv_horz` (below, "Generic MakeVPort window").
  - Fonts and Text (spec graphics-text-v34, 2026-11-04): `text.s` links RAM copies of topaz 9 then topaz 8 (strikes
    and CharLoc tables generated by `tests/mk_font8x8.py`: topaz 9 stretches columns 2 and 4 of the 8x8 glyphs into
    a 10x9 cell), `it_prefsinit` makes the Preferences font the default font. Text keeps the "string" path for an
    8-pixel font without style or spacing; anything else goes through `tx_line`: pass 1 measures the extent and
    drops the characters past the 1.3 buffer width (destination row + 4 bytes), pass 2 ORs the glyphs into an
    AllocMem'd one-plane buffer, applies bold/italic/underline row by row and draws it with one BltTemplate.
  - Lines (spec graphics-line-v34, 2026-11-04): `dr_line` finds whether both ends lie in one ClipRect (or there is no
    layer): the unclipped engine then draws with the +$1F phase, ONE_DOT and the COMPLEMENT first dot; otherwise
    each crossed ClipRect gets a clipped piece whose phase comes from linpatcnt. `ln_draw` walks the line from its
    start and plots by CPU with a per-plane operation for 1 and 0 pattern bits; solid horizontal/vertical lines
    without COMPLEMENT go through dr_rect. gfx_Draw updates cp, FRST_DOT and the counter (once more with a layer).
  - Raster functions (spec graphics-raster-v34, 2026-11-05): `mt_tab` holds the §2.2 minterm per draw mode and pen
    bit pair; the setters fill rp minterms[] from it (`mt_set`). `dr_rect` takes pens and mode as parameters (d4, d5,
    d7) and derives each plane's operation from its minterm: solid -> set, clear, invert or skip the plane; pattern ->
    K/S/I bytes for pattern bits 1 and 0 combined per byte by `rc_kpx`. RectFill, SetRast (JAM2, pen A = pen B), the
    solid line fast path and the ScrollRaster strips all use it. Without a layer, a RectFill crossing the left or
    right edge goes through `rf_wrap` (linear addresses clipped to the plane, pattern row kept through DC_OY).
    ScrollRaster computes the clamped rectangle, Rc (clipped to the area) and the moved destinations; dx = 0 keeps
    `sr_vert` (blitter fast path, row copies through the ClipRects), otherwise `sr_move` copies by ClipBlit slices;
    `sr_strips` fills the vacated strips and `sr_damage` (SIMPLE layers) moves the DamageList and adds the exact
    visible destinations whose source ClipRect is hidden without backup. Probe: `tests/graster_probe.sh`.
  - Console window units (issue #26, 2026-11-05): `cu_geom` records the window Width/Height in the private CU_WINW;
    `cu_write` compares it with the window first and calls `cu_resize` on a change (new geometry, SMART_REFRESH
    band clearing through `cu_edges` + `cu_fill`, cursor and position rules of console-keymap §3.9).
  - exec RawDoFmt (spec exec-rawdofmt-v34, 2026-11-05): `rawdofmt.s` parses `%[-][0][width][.limit][l]type` in that
    fixed order; only d/x/s/c are conversions, any other type character is echoed without data or padding (%b
    included). Width and limit are accumulated in 16 bits; the limit (0 = none) truncates every field text, the pad
    count is the signed 16-bit width - length, and the pad character goes on the padding side only. State that must
    survive a PutChProc call lives in the registers a 1.3 PutChProc preserves (a4 format, d2 data cursor, a5 field
    text, d3/d5/d6 counts and pad); PutChProc is entered through jsr (a2) with d0 zero-extended, a1 = data cursor and
    the caller's a6, 64 bytes below the caller's SP (68 while padding). A format ending inside a conversion stops at
    its terminator. Exit: d0 = a1 = next data item, a3 restored. Probe: `tests/rawdofmt_probe.sh`.
  - exec messages, ports, I/O, libraries and devices (spec exec-messages-io-v34, 2026-11-05): `pm_queue` (ports.s)
    is PutMsg with a message type (NT_MESSAGE, or NT_REPLYMSG for ReplyMsg) written inside the bare Disable, then the
    port action by `mp_Flags AND 3` when `mp_SigTask` is not NULL (Signal, Cause, nothing, call of the routine);
    `raw_enable` keeps D0/D1/A0/A1, so the routine's values come back. exec no longer marks requests: a device that
    leaves a request pending sets NT_MESSAGE itself (timer, keyboard, gameport at BeginIO, audio, console read).
    OpenLibrary's `ol_walk` repeats FindName from the last match, keeping the last node seen so that "present but too
    old" (no load) differs from "absent" (base name, then ram_loadmodule, then one more walk). SumLibrary (execmisc.s)
    is shared by SetFunction and AddLibrary/AddDevice. Probe: `tests/exec_msgio_probe.sh`.
  - exec memory and signal semaphores (spec exec-memory-semaphores-v34, 2026-11-05). `memory.s`: every allocator
    works in 8-byte units (sizes round up; Deallocate/FreeMem/AllocAbs round the start down and the end up); a header
    matches when its attributes hold every low-word bit of the request; first fit from the lowest address, carved
    from the start of the chunk. FreeMem of an address in no header is the dead-end Alert $81000005, a range that
    overlaps a free chunk (FreeMem or Deallocate) the dead-end Alert $81000009, both raised before any change.
    AllocEntry/FreeEntry moved here from `execmisc.s`: the copy is AllocMem(16+8n, MEMF_CLEAR), zero lengths are
    skipped, a failure returns me_Reqs|$80000000 (or $80010000) and leaks the copy as 1.3 does. `semaphores.s`
    (ObtainSemaphoreList/ReleaseSemaphoreList moved here from `execmisc.s`): the releaser hands the semaphore over
    (owner := head waiter, ss_NestCount left at 0, Signal $10) and the woken task counts its level;
    ObtainSemaphoreList queues each semaphore's own ss_MultipleLink in a first pass and waits in a second;
    ReleaseSemaphore of a free semaphore is the dead-end Alert $81000008. CopyMemQuick copies size & ~3 bytes.
    Register contracts of spec §5 (AllocMem keeps D1, FreeMem keeps A1, Obtain/Release keep every register...).
    Probe: `tests/exec_memsem_probe.sh` (MSP_ALERTS=1 adds the dead-end alert vectors, one boot each).
  - mathffp.library 34.1 (spec mathffp-v34, 2026-11-05): `src/exec/mathffp.s`, base without private data (no data
    table: the init function names it and sets version 34.1, the ID string and LIBF_SUMUSED). Add/Sub/Mul/Div save
    d2-d6 and share `ffp_pack` (mantissa in bits 31-8 of d2, exponent in d3.w, sign in d4.b; exponent < 0 -> 0,
    exponent 0 kept only when negative, > 127 -> `ffp_sat`, +-$FFFFFF7F with V). SPAdd keeps 8 guard bits and a
    33rd carry bit, rounds half up then normalises; SPMul forms the top 32 bits of the 48-bit product with four
    mulu; SPDiv runs a restoring division for 24 or 25 quotient bits plus a rounding bit (a normalised divisor gives
    the integer part with one compare, an unnormalised one sends the 24 dividend bits through the loop too). A zero
    divisor executes a real `divu` by zero, so the task's tc_TrapCode sees vector 5. SPCmp compares signed keys
    (exponent:mantissa with the mantissa's top bit inverted, complemented when negative). Expunge removes and frees
    the base when its open count is 0 (ramlib's low-memory expunge then really drops it, as on 1.3): trackdisk
    checks AvailMem before its fast-memory cache for that reason. Probe: `tests/mathffp_probe.sh`.
  - CON: handlers: the boot console handler (`conhandler.s`) now replies through dp_Port (returnpkt) instead of
    ReplyMsg, and both handlers answer ACTION_DISK_INFO with id_InUse = their console IOStdReq (SetMap sends
    CD_SETKEYMAP to its unit). In line mode, CSI sequences (cursor and function keys) are skipped.
  - Verified under FS-UAE: the German disk boots to the Workbench; in its CLI, z and y are swapped and the umlaut keys
    give their Latin-1 codes (shown as blocks: our 8x8 font is ASCII only).
  - graphics race fixed (user report: Guru #00000003 when launching Calculator from the German Workbench, after a few
    launches): `dr_ctx` read the layer's ClipRect list and bounds BEFORE taking the layer lock. While the Workbench
    redrew the screen title ("free memory"), Calculator's OpenWindow rebuilt the layers in another task; the
    Workbench then walked the freed old list (a node reused as a RegionRectangle -> bitmap pointer = bounds 639, 69 ->
    address error in RectFill). The lock is now taken first. Reproduced deterministically with Workbench
    double-clicks (tests/dskchg_run.sh), fixed: no failure over 9 launches.
  (7g) **Polygon and ellipse fills, Flood, Amiga-key cat** (2026-10-28; spec
  `docs/analysis/graphics-area-v34.md`).
  - graphics (`src/graphics/area.s`): InitArea (−282), InitTmpRas (−468), AreaMove/AreaDraw/AreaEnd (−252..−264),
    AreaEllipse (−186), DrawEllipse (−180), Flood (−330). The vertices are recorded as in 1.3:
    - flags $00 move, $02/$03 draw, | $04 outline, $83 then $02 ellipse;
    - −1 when the table is full;
    - closing by AreaDraw through its LVO, isolated AreaMove replaced.
    AreaEnd builds a one-plane mask with the processor, in three passes:
    - crossing points in XOR (lines [top, bottom[ of each non-horizontal edge, line bounds of the ellipses);
    - filling of each line;
    - complete edges drawn by Draw's unified Bresenham, in the direction of the edge (pentagram pixels
      identical to 1.3). They are erased if DrawMode = JAM1 and AreaPtSz = 2, like 1.3.
    Then rendered line by line by RectFill, then Draw/Move outline in AOlPen if AREAOUTLINE. DrawEllipse:
    Kennedy's algorithm in two sets, points set through the WritePixel LVO. Flood: 4-connected fill by
    lines (ReadPixel), boundary AOlPen (mode 0) or starting colour (mode 1). Differences kept:
    - the table is not translated and no entry beyond Count is read (no stray point, T27);
    - without TmpRas (or with too small a TmpRas), AreaEnd allocates its mask instead of writing into low memory;
    - Flood does not allocate TmpRas.Size bytes of chip: it succeeds where 1.3 returns 0 (T32).
  - RectFill: AREAOUTLINE outline (interior shrunk by one pixel in COMPLEMENT, Move/Draw in AOlPen and JAM1, cp in
    (xmin, ymin)); multicolour pattern (negative AreaPtSz, 2^n words per plane).
  - Probe `tests/garea_probe.sh` on our ROM: 34 tests; T1–T6, T8–T10, T13–T16, T18–T26, T29–T31 and T33
    identical to the spec's vectors, T27/T32 = differences above.
  - intuition (`menus.s`): a COMMSEQ item displays its letter on the right, preceded by the Amiga key symbol. This
    symbol is a small cat (23 × 8 in hires, 14 × 8 in lowres, drawn for KickSlopStart). Right-Amiga keyboard
    shortcuts are handled (next point). Visual probe `tests/menucat.s`.
  - intuition, Right-Amiga shortcuts (spec intuition-input-menus-v34 §3.11, 2026-10-28):
    - **handler** (`it_keyin` then `mn_keyshort`): the key pressed with RCOMMAND is converted by the keymap
      (`kbd_cook`). An active window with a bar is required, without a requester, without an open menu and without RMBTRAP.
      The search goes in the order menus, items, sub-items; it compares `Command & $5F` (COMMSEQ is not
      tested) and an item with sub-items only compares those. Found: the event is swallowed (IECLASS_NULL,
      the release goes through normally) and the ring receives IT_MENUKEYCODE (x = code, y = qualifier).
    - **input task** (`mn_keypick`): if menu, item and sub-item are enabled, `mn_select` (CHECKIT, as
      with the mouse) then MENUPICK with the code; otherwise MENUPICK MENUNULL. The key's qualifier goes into
      im_Qualifier.
    - No MENUVERIFY (absent from the mouse path too).
    - Probe `tests/menucat.s` and the `keyraw` command of `tests/dskchg_run.sh` (Super_R = Right Amiga): O → $F800,
      S → $F820, disabled item → MENUNULL, Q alone → nothing; mouse choice unchanged ($F800).
  - intuition, menu checkmarks (§3.5): OpenWindow sets `Window->CheckMark` (+$64) = NewWindow.CheckMark, otherwise our
    internal checkmark (hires 15 × 8 or lores 9 × 8 depending on the screen, LeftEdge 2, cat format): a cat paw
    print. The first drawing (a tick stroke) looked too much like the 1.3 image, which the spec shows: replaced
    after the audit of 2026-10-29 (docs/audit/specs-review.md).
    A CHECKIT and CHECKED item receives it at (x of the item, y of the item + TopEdge of its ItemFill). The
    toggling is still done on closing (mouse) or on the shortcut: no redrawing in an open box. Probe
    `tests/menucat.s`, menu "Option": "Coche" checked at the start, "Bascule" checked then unchecked by Right-Amiga+B.
  - intuition, submenus (§3.5, §3.7): pointer on an item that has sub-items → sub-item box
    (simple layer on top; the item box is now a SMART layer, restored as is when the sub-item box
    closes). Extent of the sub-items (relative to the item) widened by the margin, bounded so as to
    touch the item, placed on it then brought back into the screen. Tracking: a touched sub-item is highlighted and
    re-highlights its parent item; outside the sub-items the box stays; another item or a title removes it. Item drawing
    factored out (`mn_drawitems`, origin IB_DOX/IB_DOY, whole box ghosted if the menu or the parent item
    is disabled). MENUPICK = sub-item << 11 | item << 5 | menu; item with sub-items without a chosen sub-item
    → MENUNULL. Probe `tests/menucat.s`, "Export": Texte → $0080 (mouse and Right-Amiga+T), Image → $0880, back on
    "Quitter": box removed, item box intact.
  (7f) **Blitter and alerts according to the graphics-blitter-v34 and alert-v34 specs** (2026-10-28).
  - graphics: BltMaskBitMapRastPort (−636: three passes of BltBitMapRastPort, source in $90, mask with the caller's
    minterm through a dummy BitMap whose planes all point to the mask, source in $90; NULL mask: nothing),
    ClipBlit (−552: clipping by the ClipRects of the source layer, hidden piece without a save = destination
    intact, then destination clipping by BltBitMapRastPort; differences: neither source SuperBitMap nor reordering of the
    ClipRects for an overlapping copy), BltBitMapRastPort and ClipBlit return 1, BltBitMap only handles the planes
    common to both BitMaps, QBlit/QBSBlit (−276/−294: immediate call in the caller's context, A0 = $DFF000,
    A1 = node, called again as long as Z = 0, cleanup if CLEANUP; difference: a blit in progress is waited for instead of being relayed
    by the BLIT interrupt). Probe tests/gblit_probe.sh: T1, T2, T8, T10, T11 identical to the real ROM; differences
    kept: T3/T4 (zero width or height: 1.3 writes 1024 lines / 64 words), T6 (1.3 truncates a BltClear at
    1024 lines), T7 (BltTemplate without a layer: we keep xSrc, see fastfonts-ff), T9 (BlitLock not held).
  - intuition DisplayAlert (−90, src/intuition/alert.s): raster 640 × height, 1 plane, background $111, text and frame
    $F20, 6 px / 3 lines frame blinking (COMPLEMENT, 46 frames counted on the beam, so interrupts off
    possible), "x, y, text, continuation" blocks read byte by byte, buttons through CIA-A PRA bit 6 / POTGOR bit 10 (left
    1, right 0, left takes priority, no timeout), sprite DMA off during the wait; raster impossible:
    0, or exec Alert for a dead-end alert. Difference: own copper list (gb_LOFlist and COP2LC diverted) instead
    of a ViewPort under which the screens slide: the rest of the display is in the background during the alert, and the screen
    comes back afterwards even after a dead-end alert.
  - exec Alert: recoverable (and exception number with a null high word) -> LastAlert, Guru "Recoverable Alert." /
    "Not enough memory." / "Software Failure." + "Press left mouse button to continue." + "Guru Meditation
    #XXXXXXXX.YYYYYYYY" (DisplayAlert(0, text, 40)), d0 = button; dead-end -> 'HELP' at $0, number at $100,
    second number (long pointed to by A5, if it is in chip) at $104, six LED blinks, RESET + jump to word 2
    of the ROM (same long); alert_boothook (role of alert.hook) displays this Guru at the next boot, before the strap.
  - Task exception (exc_default): Guru "Software Failure." #<vector>.<task>; left = restart like
    1.3, right = task suspended (no ROM-Wack); exception in supervisor: dead-end alert (before: silent
    stop). Proven by tests/alert_probe.sh (modes 0 and 2) on our ROM, by a capture of the Guru at the next
    boot ("Software Failure. … Guru Meditation #80000000.00000000", blinking frame) and by a bootblock with an
    illegal instruction (Guru #00000004.<task>). DisplayAlert goes through COP1LC (at boot, no view chains
    to COP2LC yet) and then restores the chaining of the loaded view, or the previous DMA bits.
  (7e) **Floppy writing in the real 1.3 format, complete graphics table** (2026-10-27, before a trial on a real
  A500; spec `docs/analysis/trackdisk-write-v34.md`). Track written: gap of 1,660 bytes, 11 sectors, tail word
  `$AAA8` = 6,815 words (~218 ms, exceeds one revolution: no remnant of the old track even on a slow drive; before:
  gap of 700 bytes, 6,334 words, fragile beyond ~1.5% slowness). Precompensation 140 ns from track
  81 on (TD_PCTRACK). TD_FORMAT no longer touches io_Actual. Probe `tests/tdwrite_run.sh` on our ROM: same DSKLEN
  ($DA9F) and ADKCON ($1100 / $3100) as the real ROM, steps A-N identical except H (1.3 writes a sector for a
  CMD_WRITE of length 0) and O (its TD_PROTSTATUS always turns the motor off), differences kept. graphics: the table
  stopped at −636 (106 vectors): a call to −642..−654 jumped out of the table; it has the 109 V34 vectors,
  SetRGB4CM (−630) and AttemptLockLayerRom (−654, AttemptSemaphore of the layer lock); BltMaskBitMapRastPort
  (−636) remains to be done (spec graphics-blitter-v34).
  (7d) **trackdisk: long tracks and incomplete tracks** (2026-10-27, reported on the ESP32 emulator
  amiga500-esp32: "Unable to load …: Error code 121" on WB 1.2, SysInfo, Caesar). Its track is 6,399 words
  (gap of 830 bytes): our decoder stopped its search 1,200 bytes before the end of the raw buffer, and the last
  sector of a read started before the gap was ignored; `td_fill` then returned a "partial" track that the
  read copied anyway, missing sector included (stale buffer contents -> invalid hunks, 121). Now:
  a header is accepted as long as header + data (TD_SECBODY, 1,080 bytes) fit in the buffer; the decoder returns
  the mask of DISTINCT sectors (a0); `td_fill` re-reads an incomplete track up to TD_FILLTRIES (4) times,
  accumulating the good sectors (a read of the wrong track cancels the accumulation); a read is only served if
  every requested sector is good, otherwise TDERR_NotSpec. Test `tests/td_decode_test.py` (unicorn, 68000): the
  real ROM code on synthetic tracks (gaps 532/700/830, tracks 0/41/159, start at each of the 11
  sectors): 99/99; the old decoder failed in 30 cases out of 33 with the 830 gap.
  (7c) **OctaMED Professional v4** (spec `docs/analysis/octamed-v34.md`, 2026-10-27): a CUSTOMSCREEN 640 x 256
  x 3 screen and a BACKDROP|BORDERLESS|RMBTRAP window; the buttons are zones tested on MOUSEBUTTONS. Fixes:
  - **boot self-tests that give back what they take**: M7B resets the CIA-A timer A latch to $FFFF (power-on
    value) after its 255-tick one-shot. OctaMED starts this timer without reloading it: at $00FF it
    ran at ~2.8 kHz, the machine saturated and the editor was never drawn. M7B also removes its test PORTS
    server, M5B its dummy vector (CIA-B bit 1, disabled).
  - **proportional gadgets**: `prop_render` and `prop_update` go through `prop_keep`, which restores FgPen, BgPen and
    DrawMode of the gadget's RastPort, often the window's. OctaMED redraws its file list after
    RefreshGList of its scroller without resetting its pens: it came out in the background pen, hence invisible.
  - **graphics**: SetRGB4 patches the master copper list for every ViewPort of the view (fragment of
    GFX_FRAG_SIZE per ViewPort); WaitTOF (−270), BltClear (−300), PolyDraw (−336), VBeamPos (−384, VPOSR/VHPOSR),
    FreeSprite (−414), GetRGB4 (−582).
  - **intuition**: ShowTitle (−282, title bar layer in front or behind, then refresh),
    ViewPortAddress (−300).
  - Proven under FS-UAE (`tests/dskchg_run.sh`): welcome screen and palette as expected, editor, FILES (disk
    list, volumes, gauge), PLAY, PLAY SONG (playback, TIMER advancing), STOP, keyboard arrows.
  - Harness: `DSKCHG_SERIAL=1` captures the serial line (ROM `-DDOSTRACE=1`), `key` command, FS-UAE keyboard joystick
    turned off (`joystick_port_1 = none`: otherwise the arrows never reach the CIA), F12+D retried.
  - Harness limitation: FS-UAE does not pass Ctrl-F1 through.
  (8) **Faithful memory releases (exec)**. Revealed by the time-at-mount change: the WB boot crashed ("Background CLI",
  global 133 absent) as soon as a non-zero time preceded SetClock, because a stack block of the background CLI had been
  reallocated. Three causes, found with the MEMTRACK tracer:
  - **RemTask only frees `tc_MemEntry`**, like the real exec. Before, RemTask and `trap2_handler` automatically freed
    the stack and `TC_SIZE`: a leak for a process (0xBC returned as 0x5C), and a double free for a task created by a
    program, which describes its memory in `tc_MemEntry` or frees it itself. Our creators (`proc_create`, demo
    tasks) go through `task_alloc` (tasks.s): AllocEntry {structure, stack} added at the head of `tc_MemEntry`, and
    `SPLOWER`/`SPUPPER` set. `task_freemem` frees each MemList with FreeEntry, computing the end of the list beforehand,
    because the list head lives in the task that the last MemList frees.
  - **FreeEntry takes the MemList in A0** (exec_lib.fd), not in A1. icon.library chains RemHead then FreeEntry,
    with the MemList in A0 and the list still in A1. With A1, we freed the list header located inside
    its DiskObject block: 16 bytes of a block still allocated (BindDrivers case with the invalid `.info` of
    SYS:Expansion). Probed on the real ROM (breakpoint on the FreeEntry vector): A0 = MemList of 10 entries.
  - **Execute** (bcpl.s) lost d5 (BPTR of the command) across runcommand, hence a freevec(0) and a leak of
    64 longs per call.
  `timer_abortio` is real: the request still queued is removed, IO_ERROR = IOERR_ABORTED, then ReplyMsg.
  **MEMTRACK tracer** (memory.s, diagnostic ROM only, the normal ROM is unchanged):
  `make BUILD=build/mt VASMDEF=-DMEMTRACK=1 KICK_ROM=build/kick13-mt.rom kick`. Each successful AllocMem or AllocAbs
  is recorded (table of 3000 entries in chip memory, pointer at `MT_TABLE`). FreeMem emits on serial:
  - "MTSZ address returned-size recorded-size caller" if the size differs;
  - "MTUNK address size caller task" if the address is unknown.
  The complete WB 1.3.3 boot no longer emits any line.
  (9) **Workbench: Clean Up and Snapshot** (workbench.s), probed on the real 1.3.
  - Probing method: measurement with the mouse and capture; positions are recorded by comparing the same icons before
    and after, at the scale of 100 screen px for 96 hires px.
  - **Clean Up**: the drawer's icons are sorted by position (X then Y), then arranged in columns from top to bottom.
    Each cell is 96 px wide and the icon is centred in it: X = 96·k + (96 − width)/2. Vertical gap: 11
    below each icon. Column change beyond the inner height of a 1.3 window (height − 20).
    The positions stay in memory.
  - On SYS: of WB 1.3.3, the result is identical to the real ROM: Utilities (11,0) and Shell (21,29), MountMF
    (104,0), System and Prefs (203), Expansion and Empty (299).
  - **Snapshot**: the position of the selected icon is written into its `.info` by PutDiskObject, without a
    requester (`pr_WindowPtr` = −1). For the disk or a drawer whose window is open, the geometry of this
    window also goes into `dd_NewWindow`.
  - The `.info` files written are read back by the real 1.3.
  (10) **Workbench screen title, Version and Last Error** (spec workbench-task-v34 §6, clean-room reviewed):
  - **5 s tick**: VBLANK timerequest, reply on the "Workbench" port. At each tick, AvailMem(0); if the value
    has changed, `RawDoFmt("Workbench release 1.2.  %ld free memory")` then SetWindowTitles(window, −1, title) on the
    backdrop and each open drawer.
  - The SetWindowTitles diverted by the disk's LoadWB turns the text into "Workbench release.      N free
    memory", as on the real ROM.
  - **Frozen message** ("message displayed" bit): DisplayBeep, then formatting into a dedicated buffer. The tick does not touch
    the title any more until the next left click or menu choice.
  - **Version**: "Kickstart version %ld.%ld. Workbench version %ld.%ld". The first two numbers are read from
    the ROM header (words +$0C/+$0E; base = $1000000 − size at $FFFFEC). The other two are lib_Version and
    lib_Revision of version.library, loaded from LIBS:, or −1 without it.
  - **Last Error** redisplays the last message, without a beep.
  - **Rename** locks the title and displays the prompt "Enter the new name.  Press return when done.".
  - **Intuition**:
    - **SetWindowTitles** (−276) and `wd_ScreenTitle`: the screen bar shows the screen title of the active
      window, otherwise that of the screen. Activation (`wn_scrtitle`) redraws the bar only when the window's
      ScreenTitle pointer differs from Screen.Title (intuition-screens §3.3): a click in Monkey Island (BACKDROP
      BORDERLESS window, both titles NULL, game drawing straight over the bar) no longer brings the bar back.
    - **DisplayBeep** (−96): colour 0 is complemented for 6 frames.
    - **Activation, intuition 34.3 rule**: OpenWindow only activates if ACTIVATE is requested, and places the window
      after the active one in the Parent/Descendant chain. CloseWindow of the active window activates its Parent, otherwise the
      first window of the screen (on our side, the frontmost), otherwise none.
    - Consequence: after `endcli`, the backdrop is active and its menus respond without a click, as on the real ROM.
  - **LoadView** now preserves d2: it was overwritten by the rewriting of the sprite pointers, which disturbed
    the callers.
  (11) **ScrollRaster with the blitter** (draw.s, `.sc_blit`): in the fast path (a single visible ClipRect covers the
  rectangle), if all the planes are in chip memory (TypeOfMem), the moved rectangle is copied with one blit per plane.
  - Channels: A constant $FFFF with the first- and last-word masks, B = source, C = D = destination, minterm
    AB + ~AC. Downwards, in descending mode: end addresses, masks swapped.
  - Otherwise, the old line-by-line CPU copy applies.
  - The blitter is taken through **OwnBlitter / DisownBlitter**, now a real lock: private semaphore `gb_BlitSem`
    in GfxBase. DisownBlitter has no effect for a task that does not own it.
  - Measurement in emulated time, 400 lines of `type ram:` in the boot window: 89 s → 70 s. The real 1.3 takes 38 s.
    Final screen identical to the pixel.
  - con.handler's serial mirror only accounts for about 3 s.
  (12) **Workbench error messages** (spec workbench-task-v34 §6.9): `wb_error(action, nom)` reads IoErr before any
  other dos call, formats the action (1.3 table), then displays "Error while %s: %ld" as a frozen message. The first
  message displayed wins.
  - **Opening a drawer**: Lock or Examine fails → "examining <drawer>"; ExNext fails (other than 232) →
    "examining directory".
  - **Launching**: LoadSeg fails → "opening <tool name>"; for a project, Default Tool as is.
  - **Rename**: ":" or "/" → "Do not use '%lc' in names"; failure other than 205 → "moving <old name>".
  - **Discard**: 205 counts as success, otherwise "removing <name>", then "removing <name>.info".
  - **Snapshot**: PutDiskObject failure → "writing <name>".
  - **Difference**: no errorreq requester before the Rename message.
  - **dos LoadSeg** now sets IoErr: 121 if the file is not an executable, 103 without memory. The code is
    set after the Close, whose reply reset `pr_Result2` to 0.
  - Compared with the real 1.3 (non-executable tool "Bad"): "Error while opening Bad: 121" on both sides.
  (13) **Workbench Info and GIMMEZEROZERO windows** (specs workbench-task-v34 §7/§7.8 and intuition-gzz-v34, clean-room
  reviewed).
  - **Info** (`wb_info`, Workbench menu item 4): Lock of the directory that contains the icon, OpenLibrary("info.library"),
    CurrentDir, GetWBObject (name "Disk" for the disk), name copied and stored through AddFreeList, lock set in the
    WBObject (+$A4; for the disk, also in the DrawerData +$1BA). Call of function −30 (A0 = A6 = InfoBase,
    A1 = WBObject), then FreeWBObject, current directory restored, CloseLibrary, drawer reloaded, UnLock.
    Without info.library: message "Info not available".
  - **Borders enlarged by the gadgets** (all windows): a gadget whose Activation carries LEFT/RIGHT/TOP/
    BOTTOMBORDER widens the corresponding border. Relative positions (GREL*): edge of the domain − 1.
  - **GIMMEZEROZERO** (screens.s): the frame layer is always SIMPLE; an inner layer is created in front of
    it, and WLayer/RPort designate it; `wd_BorderRPort` (+58) is the frame's. Close, depth,
    moving and resizing act on both layers. GZZGADGET gadgets are in the frame, the
    others relative to the interior (`gad_rect`, `gad_rp`).
  - **Gadget drawing order like intuition 34.3** (`gad_drawrev`): a range is drawn in reverse order, so that the
    first gadget of the list ends up on top. This behaviour is used by OpenWindow, by the frame repair and by
    RefreshGadgets. info.library needs it: SAVE and QUIT are at the head of the list, in front of a filler that
    covers them.
  - **Bug fixed**: `gad_comp` (highlighting by complement) saved 9 registers and only restored 8.
    Any click on a GADGHCOMP gadget of this path would have ended in SOFTWARE FAILURE.
  - Proven under FS-UAE (WB 1.3.3 disk, Expansion drawer): window identical to the real 1.3. QUIT closes the window.
    SAVE writes the comment typed in, which reappears on reopening.
  (14) **Text: "string" path** (draw.s, `.tx_try` / `.tx_str`). It applies in JAM2 without COMPLEMENT, without
  style, fixed 8-pixel font (no CharSpace nor CharKern, zero TxSpacing), and only if the whole range
  fits in one ClipRect. This is the case for the console.
  - Per slice of 16 characters at most, the glyph pointers are computed once.
  - Then, plane by plane and line by line: byte = (glyph AND m1) XOR m2. m1 is 1 if pens A and
    B differ on this plane, m2 is the bit of pen B; INVERSVID does m2 ^= m1.
  - The stream is shifted by x & 7; the out-of-range bits of the two edge bytes are kept.
  - A glyph of another width, or not byte-aligned, falls back to character-by-character rendering.
    A range straddling ClipRects disables the path for the rest of the call.
  - Measurement, 400 lines of `type` in the boot window (production ROM, emulated time): 70 s → 45 s. The real
    1.3 takes 38 s. Final screen identical to the pixel.
  - Breakdown before the fix, obtained through variants: without `Text` 35 s, without scrolling 59 s.
  - Side effect on a dev probe: the "AUDIO PLAY" probe (pri 0) observes by polling the window
    "w1 rendered, w2 in progress" (~210 ms). With a faster console, the `hnd` boot displays more, with its
    serial copy under Forbid; the probe only ran about 1,300 times over 420 ms and missed the window
    (`d5` = 1). It now runs at pri 5, above the shell and the console. audio.device is not at fault.
  (15) **Workbench Duplicate** (spec workbench-task-v34 §6.6 and §7.9, clean-room reviewed; probed on the real 1.3).
  - **Object** (`wb_duplicate`): CurrentDir of the drawer, Lock of the original (failure: "accessing <name>"), new name through
    icon BumpRevision (−108, "copy of …", truncated to 25 characters).
  - **Icon**: the original's WBObject is read (GetWBObject), shifted by +30/+15 and written under the new name by
    PutWBObject (−36) **before** the data, then restored and returned. The icon is then read back; on failure,
    "Cannot read info file <name>" and nothing is copied.
  - **Display**: the icon is added to the drawer and drawn without re-reading the drawer; the original stays selected.
    An icon with the same name already displayed is replaced, and the drawer redrawn.
  - **Copy** (`wb_cptree`): recursive, Open/Read/Write with a 4 KB buffer. 1.3 reads and writes 512 bytes at a time through
    two coroutines, which changes nothing observable. Messages "accessing / opening / reading / writing /
    examining" like 1.3. Protection, date and comment are not copied, as in 1.3.
  - **Disk**: launches its default tool (DiskCopy) with the disk as argument; without a tool, "This disk cannot be
    copied".
  - **dos DeviceProc** (−174): returns the handler's port. IoErr is the lock of an assign, 0 otherwise. DiskCopy needs it.
  - Compared with the real 1.3 (Duplicate of the Expansion drawer): same name, same `.info` (position 233,15) written before the
    directory. Copy of Prefs: 8 files identical byte for byte.
  - **DiskCopy 1.4 works** from Duplicate of the disk (spec intuition-requesters-v34 §5-§7). Three fixes:
    1. **DF0: handler — returnpkt reply**: the packet goes back to `dp_Port` through PutMsg, and `dp_Port` receives the handler's
       port. Before, ReplyMsg went through `mn_ReplyPort`, which DiskCopy does not fill for its ACTION_INHIBIT:
       it waited forever.
    2. **ACTION_INHIBIT** (31) accepted. On inhibition, the modified bitmap is written; when lifted, it is forgotten
       and will be re-read (`ow_inhibit`).
    3. **AutoRequest conforming to BuildSysRequest**:
       - window at (0,0), title of the calling window ("System Request" without it), pens of that window;
       - flags NOCAREREFRESH, ACTIVATE, SIMPLE_REFRESH, DEPTH, DRAG and SIZING, minimum size 88×24;
       - IDCMP pflag | nflag | GADGETUP | RAWKEY;
       - requester over the whole interior: background in pen 1, frame inset by one pixel in pen 0 (uprights two
         pixels wide), body at its corner;
       - buttons: text + 12 wide, font + 6 high, positive at 14 from the left edge, negative at 13 from the right edge,
         4 pixels above the bottom; inner rule in pen 0 and outer frame in pen 3;
       - Amiga-V / Amiga-B handled (no effect as long as RAWKEY is not routed to the windows).
    - Difference at the time (requester drawn in the window, without a layer): lifted in (30), AutoRequest now goes through
      BuildSysRequest and Request.
  - Proven under FS-UAE:
    - the "Put SOURCE disk" prompt is identical to the real ROM, apart from the window dressing (right border and
      size gadget);
    - Cancel ends DiskCopy, Continue starts the reading;
    - Discard's confirmation is displayed in the new format.
  (16) **Keyboard to the windows (RAWKEY) and Alt/Amiga qualifiers.**
  - **keyboard.s**: `KBD_QUAL` also tracks left/right Alt and left/right Amiga ($64-$67), according to the public bits
    IEQUALIFIER LALT $10, RALT $20, LCOMMAND $40 and RCOMMAND $80. The conversion to characters (kbd_cook) still only uses
    Shift, Caps and Ctrl.
  - **intuition**: when no text gadget is active and the active window has requested RAWKEY, the key is
    reserved for it:
    - the event is neutralised for the console;
    - the key goes through the input ring, releases included;
    - it is sent as a RAWKEY IntuiMessage, with the raw code and the qualifier (`wn_sendkey`).
  - AutoRequest therefore responds to Amiga-V and Amiga-B. Proven by DiskCopy: Amiga-V is equivalent to Continue, as on the
    real 1.3.
  - **Harness**: the `keyraw:` token sends a key without releasing the held modifiers. `xdotool key
    --clearmodifiers` released Super before the V.
  (17) **Window frame like intuition 34.3** (spec intuition-frame-v34, clean-room reviewed: geometry only,
  no bitmap transcribed).
  - **graphics RectFill + SetAfPt**: a non-null `rp_AreaPtrn` makes a patterned fill. The pattern is anchored at
    the layer's origin (line y modulo 2^AreaPtSz, bit 15 = x ≡ 0 modulo 16); bits at 1 go to pen A, bits at 0 to
    pen B in JAM2 (left as is otherwise).
  - **wn_border**, in the spec's order:
    1. left, right and bottom borders cleared in pen 0;
    2. outline in BlockPen: uprights of BorderLeft/2 pixels at both edges, top and bottom lines. The right
       border of a resizable window therefore looks thin, as on 1.3;
    3. title bar background down to BorderTop − 2;
    4. title at the start of the title area (30 after the close gadget in hires);
    5. with WINDOWDRAG, drag pattern (double lines in DetailPen) from the end of the title + 3 to the end of the area − 3;
    6. application gadgets;
    7. system gadgets **on top** (at the head of the list in 1.3);
    8. on an inactive window, a veil of one pixel in four in BlockPen.
  - **Activation** (`it_setactive`, the only point of change): the old window receives the veil, the bar of the
    new one is redrawn.
  - **System pictograms** (close, depth back and front, size; hires and lores): redrawn from their
    geometric description, as lists of rectangles. Their positions and the click zones come from a table per
    resolution (`wn_geo` / `sc_geo`), shared by the screen bar.
  - When RefreshGadgets starts from the head of the list, and when repairing the interior of a GZZ window, the system
    gadgets are redrawn last. Without this, Info's filler covered the size gadget.
  - Compared with the real 1.3: title bar (pattern, veil, pictograms) of the disk drawer and of the Info window;
    activation by click; close and depth-to-back on a drawer.
  - **Click on a system gadget** (close, depth):
    - on press, its box is inverted (GADGHCOMP); `IB_SYSACT` and `IB_SYSWIN` remember the gadget and its window;
    - on release, the box returns to its normal look, and the action (CLOSEWINDOW, WindowToBack, WindowToFront) only happens
      if the pointer is still on this gadget;
    - closing the window in the meantime forgets the press (`gad_forget`).
  - **Info's WindowToBack**: nothing changes on screen, exactly as on the real 1.3 (probed). The revealed drawer
    is SIMPLE_REFRESH, and only the Workbench redraws it; it is blocked in info.library as long as Info is open.
  (18) **Proportional gadgets, drawer scroll bars, extensible LoadSeg** (specs intuition-prop-v34 and
  workbench-task-v34 §8, clean-room reviewed: behaviour and geometry only).
  - **intuition (gadgets.s)**: PROPGADGET (type 3) with PropInfo (Flags, HPot/VPot, HBody/VBody, CWidth/CHeight,
    HPotRes/VPotRes, LBorder/TBorder).
    - AUTOKNOB, FREEHORIZ, FREEVERT, PROPBORDERLESS, KNOBHIT.
    - Knob geometry in the inner area (`prop_prep`, `prop_knob`), drawing (`prop_render`).
    - Click outside the knob: move by one page. Click on the knob: live-tracked dragging (`prop_track`, called
      from movement tracking), FOLLOWMOUSE relayed.
    - `ModifyProp` (−156) and `NewModifyProp` (−468). `gad_propinit` at OpenWindow and AddGList.
  - **workbench.task**: each drawer has 6 gadgets (horizontal and vertical bar, four arrows, images in CHIP)
    and a scroll origin (DR_SX/SY).
    - The extent of the contents (`wb_content`) sets Body and Pot (`wb_bars`); arrows and knob scroll (`wb_scrollto`).
    - The origin is applied to drawing, to clicks and to icon drops, and saved on snapshot (dd_CurrentX/Y).
    - Drawer of a disk: fill gauge (Info → InfoData, `wb_gauge`), as on the real 1.3.
    - Compared with the real ROM: icon positions, gauge and bars identical; scrolling 49 px per arrow.
  - **dos LoadSeg**: extensible read buffer (32 KB, doubled as needed). A file of more than 32 KB (Preferences,
    56,180 bytes) was truncated and crashed.
  - **Remaining differences**:
    - the held knob is invisible (our DetailPen is 2);
    - a partially visible icon was not drawn: fixed in (29) (DamageList + BeginUpdate, not InstallClipRegion);
    - the arrows did not repeat (INTUITICKS absent): fixed in (28).
  (19) **Preferences: SetPrefs, loading of devs:system-configuration, PointerTicks** (spec intuition-prefs-v34,
  clean-room reviewed; Preferences 34.66 is displayed and shows the same values as the real 1.3).
  - **graphics SetFont** no longer touches D0: Preferences tests on return the D0 left by its OpenFont (silent
    exit otherwise). **SetRGB4** (−288): ColorTable, MOVE of the ViewPort's fragment and of the master list.
  - **intuition (prefs.s)**: current 232-byte copy in IntuitionBase.
    - GetPrefs (−132) copies it; GetDefPrefs (−126) copies the default values and the pointer image; bounded
      signed copy, ViewInitX/Y replaced by the view offsets.
    - SetPrefs (−324): copy, ext_size at 0, then default font (topaz 8 or 9 according to FontHeight), font of
      the WB screen, view offset, colours 0-3 and 17-19 of the WB screen (SetRGB4), pointer image and offset;
      `inform`: NEWPREFS to each window that requested it.
    - Read on the fly: DoubleClick (Preferences delay), PointerTicks, XOffset/YOffset, WB colours at OpenScreen.
  - **Pointer**: one mouse count is worth one hires pixel (half a line in Y) divided by PointerTicks, as on
    1.3 (measured on the real ROM); our positions being lores, each delta is divided by 2 × PointerTicks with the remainder
    carried over. The pointer previously moved twice too fast.
  - **dos (initial CLI)**: after the assigns, `devs:system-configuration` (exactly 232 bytes) goes to
    SetPrefs(…, 232, TRUE). Intended differences: colours 0 to 3 remain those of the project theme; the
    ext_size extension is ignored (V34 intuition caps at 232).
  - Default values from the spec, except colours (theme), pointer colours and offset (our image).
  - Preferences' centring frame (PROPGADGET without AUTOKNOB, background in the window's DetailPen, inherited from the screen)
    is black on our side instead of colour 0: consequence of the theme (DetailPen 2 on the WB screen), not a rendering bug.
  - **Not done**: rows/columns adjustment (RowSizeChange/ColumnSizeChange stay 0). Done since: RemakeDisplay, and
    KeyRptDelay/Speed passed to input.device (key repeat).
  (20) **Caesar loads from the floppy** (spec caesar-boot, clean-room reviewed; path identical to the real
  1.3: FAIRLIGHT intro, click, `play caesar`, language choice, title screen, game menu).
  - **graphics, 1.3 copper scheme**: COP1LC points to a copinit (wait for line 12, MOVE COPJMP2); LoadView
    and a VBlank server (pri 10) write COP2LC with the list of the displayed view. A program that writes COP2LC
    with interrupts off (Caesar's FLT intro) has its list displayed until it re-enables them.
    Since 2026-11-04 (issues #22/#25) LoadView strobes COPJMP1 only when the copper was off: a running copper takes
    the new list at the next frame (graphics-display §7.1), and intuition's `it_remake` merges into NEW lists
    (old ones taken under Forbid), LoadView, WaitTOF, then FreeCprList of the old ones (intuition-screens §5.2).
    The list the copper is running is never rewritten mid-frame, which garbled screen drags in the upper half.
  - **intuition RemakeDisplay / RethinkDisplay** (−384/−390): copper list rebuilt from the front screen.
    `caesar.boot` switches the active screen to 1 plane (Depth := 1, FreeRaster of plane 2) then calls RemakeDisplay; without
    it, the copper displayed the freed plane (stray pixels).
  - **streaming dos LoadSeg** (`ls_load_stream`): 2 KB read buffer refilled by Read, large hunks read
    directly in place, IoErr 103 (memory) or 121 (format). The shell loads its commands with LoadSeg instead
    of reading the whole file. `csr.exe` (126 KB packed, 657 KB of hunks) did not fit with a whole-file
    buffer and exited with "Error code 121".
  - **Overlay executables (2026-11-06, DPaint III)**: `ls_load_stream` keeps a hunk table of `table_size` BPTRs
    (0 = hunk not loaded) instead of content addresses. A whole-program load stops at `HUNK_OVERLAY` ($3F5): it reads
    the N+1 longwords of overlay table that follow N, requires the overlay manager header at the start of the root
    code (`$0000ABCD` at +4) and fills +8 = BPTR FileHandle (left open), +12 = APTR overlay table, +16 = BPTR hunk
    table (+20, the global vector, untouched). Both tables are AllocMem blocks with their size in the longword before
    them. The manager then calls `LoadSeg(0, table d2, fh d3)` after a `Seek` to the node's file offset; that form
    loads one node (`HUNK_HEADER` whose table_size equals its first hunk, `first = last` = node hunk, contents,
    `HUNK_END`, `HUNK_BREAK` $3F6) into the caller's table, bounded by that table's size, and leaves fh open.
    `dos_unloadseg` recognises an overlay root (marker, and `table[0]` = the seglist being freed), closes the file
    and frees both tables before the chain. `LoadSeg` returns its result in D1 as well: DPaint III's manager tests
    D1 after `Seek` and `LoadSeg` and retries forever when it reads a failure there. Contract read from DPaint III's
    own overlay manager and file layout (third-party program).
  - After `caesar.boot`, the WB screen has only one plane: the theme's pen 2 merged with the background (invisible text,
    "blind" typing). The console now takes the colour next to the background when text and background fall on the
    same colour once reduced to the planes of the BitMap (white on green).
  (21) **exec/dos compatibility with the intros and games of the ADF suite** (spec cracktros-exit, loadwb-13; black-box
  probes `tests/memmap.s` and `tests/reslist.s` on the real ROM). Scooby-Doo gets to the title screen, Monkey Island and
  SimCity return to the Workbench after their intro, as on the real 1.3.
  - **ExecBase in LibList** (first library, before expansion then graphics): some programs find
    GfxBase there through `ExecBase->ln_Succ->ln_Succ` to restore the copinit.
  - **Public IntVects** at ExecBase+$54 (16 × {iv_Data, iv_Code, iv_Node}); SetIntVector returns the old Interrupt; the
    server lists stay in a private block (EB_INTSVL). graphics installs `bltsrv` (GfxBase+$76) through
    SetIntVector(INTB_BLIT) with is_Data = GfxBase and its VBlank server in `vbsrv` (+$4A): some intros read
    `IntVects[INTB_BLIT].iv_Data` to find GfxBase.
  - **ExecBase, jump table and supervisor stack in low chip** (without slow RAM; current map: "Low chip memory map"
    above): table $1000-$1276, ExecBase $1276, region of the
    multi-header test $1500-$2500 (margin below the stack afterwards), supervisor stack $2500-$3500, heap $3500-$80000. The top of
    chip stays free as on the real 1.3 (intros: routine at $7F000, stack at $7FFFE, planes at $70000+).
    **With slow RAM** (coldstart-hardware-v34 §4.1), the jump table and ExecBase go to the bottom of it instead:
    ExecBase $C00276 (ROM) or $C40276 (soft-kick image, which fills $C00000-$C3FFFF), and the "Fast Memory"
    MemHeader starts right after ExecBase's positive part (since 2026-11-05 the supervisor stack moves to the top of
    slow RAM too and the chip heap starts at $1000; see "Low chip memory map"). `slow_probe` (`memory.s`) runs before ExecBase is built
    and gives `MaxExtMem` (+$4E, end of the slow RAM, 0 without), which `add_slow_memory` then uses. Zool loads over
    low chip, then reads MaxLocMem/MaxExtMem to choose where to copy its code ($C10000 with 512 KB slow); with
    ExecBase in chip or MaxExtMem at 0 it overwrote its own VBlank routine and never read fire. The exec code jumps
    through the vectors of `*(4)` (Switch, Schedule, Dispatch), never through a fixed address.
  - **No TRAP vector used by exec**: Wait/yield/RemTask(self)/Supervisor enter supervisor mode through a
    privilege violation at a known site in the ROM (EXEC_SVC macro: `ori.w #0,sr`, magic word, address of the
    service; handler at vector $20). Programs often install their code at the TRAP #0 vector to switch
    to supervisor; TRAP #0-#15 now all go to the task's tc_TrapCode.
  - **Initial Resident list**: system "CLI" node (usage -1, seglist = ROM CLI). EndCLI decrements there the counter
    of the "CLI" node it looks for; without it, it decremented address 4 (ExecBase pointer) and everything collapsed
    (end of startup "endcli" without a prior `resident CLI`). The real ROM has FileHandler, Restart and CLI; we do not
    have BCPL seglists for the first two.
  - The exception handler restores SERPER before writing "SOFTWARE FAILURE" (a program may have changed the
    port speed).
  (22) **SimCity and Monkey Island launched from the CLI** (spec monkey-startup; dos trace `-DDOSTRACE=1`). SimCity
  reaches its menu, Monkey Island its title screen ("Appuyez sur ENTER", credits).
  - **console.device**: OpenDevice on unit -1 (CONU_LIBRARY, without a window) and **RawKeyConvert** (−48): character through
    kbd_cook, CSI sequences for the arrows, F1-F10 and Help (Shift variants), 0 on a release, -1 if the buffer is
    too short.
  - **graphics**: LoadRGB4 (−192); user copper lists **UCopperListInit** (−594), **CMove**, **CWait**, **CBump**
    (−372/−378/−366); MakeVPort copied `vp_UCopIns` at the end of the fragment (WAIT brought back to the real line, crossing
    of line 255, CEND; MrgCop reads it directly since 2026-11-10), FreeVPortCopLists frees them. Monkey places a COP1LC/COPJMP1 jump there to its own lists.
    **Blitter DMA active from init**: a program that saves then restores DMACON (defjam intro) otherwise turned it off
    for good, and the game's first WaitBlit never returned.
  - **OFS**: direct Seek through the block tables of the header and of the extension blocks (block pos/488), instead of
    following the chain of data blocks.
  - Remaining: Monkey's music player takes vector $78 (level 6) without chaining; our MICROHZ is on
    CIA-B (level 6), the real timer.device on CIA-A. The keyboard feeder and the console handler wait on MICROHZ.
  (23) **Keyboard under WinUAE** (reported by the user; spec keyboard-handshake-v34 for reference). The indexes
  of the feeder's buffer (KBD_FHEAD/KBD_FTAIL) were never initialised: FS-UAE zeroes RAM at power-on,
  WinUAE (like a real machine) does not; an odd index caused an address error in the keyboard interrupt at the
  first key press, which stayed stuck at level 2 (no more handshake, no more keys at all, mouse intact). The
  coldstart now zeroes the whole low-RAM variable area ($500-$800). Diagnosed under WinUAE Linux
  (Xvfb, `SDL_VIDEO_X11_XINPUT2=0 QT_XCB_NO_XI2=1`, window focus) with colour milestones (COLOR00 of the
  displayed copper list) in the interrupt, for lack of serial and debugger.
  (24) **PrintIText/DrawBorder leave the RastPort intact; ClearEOL/ClearScreen** (reported by the user: SysInfo's
  MEMORY page unreadable after NEXT/PREV). SysInfo erases its values by writing spaces, relying on
  the pen and JAM2 mode set once and for all in its window's RastPort; the rendering of the clicked gadget
  (internal PrintIText) left pen 1 / JAM1 there -> invisible spaces, overlapping values. Black-box probe
  `tests/itextstate.s`: on the real 1.3, PrintIText and DrawBorder leave pen A, pen B and mode intact;
  ours now save and restore them. graphics: `ClearEOL` (−42: from cp_x to the right edge, over the
  height of the font aligned on the baseline) and `ClearScreen` (−48: same then everything below), colour =
  pen B in JAM2, 0 otherwise; pixels identical to the real ROM (probe `tests/cleareol.s`).
  (25) **SCREENQUIET screen: never a title bar**. SysInfo opens its screen as CUSTOMSCREEN | SCREENBEHIND |
  SCREENQUIET (trace of the OpenScreen/OpenWindow calls: Type $118F; BORDERLESS non-BACKDROP window; ShowTitle
  never called). OpenScreen did not create a bar layer, but activating a window (`wn_scrtitle`) called
  `sc_drawbar`, which fell back on the RastPort of the whole screen: black bar drawn over the window at the
  first click. `sc_drawbar` no longer does anything without a bar layer (like the real 1.3, which displays no bar).
  End-of-step ADF suite now under **WinUAE Linux** (`tests/adf_suite_winuae.sh`, serial through
  `unix.serial_port`) instead of Amiberry.
  (26) **Zorro II autoconfig** (`src/exec/expansion.s`, spec `docs/analysis/autoconfig-v34.md` produced by a separate
  analysis agent, reviewed for no transcribed code). ExpansionBase with the V34 layout ($1C8: eb_BoardList $3C, eb_MountList
  $4A, table of 256 slots of 64 KB $58, binding semaphore $158). The resident's init (pri 110, after the slow RAM)
  frees the memory space $200000-$9FFFFF and the I/O space $E90000-$EFFFFF, then ConfigChain($E80000): reading of
  each board's ROM (17 bytes, type not inverted, validation + 11 re-reads), first-fit slots (I/O
  first below 8 slots; 4 MB at $200000 then $600000), address written to register $48 (high nibble last),
  RAM added by AddMemList(MEMF_FAST|MEMF_PUBLIC, pri 0, "expansion ram"), DiagArea copied (nibble /
  byte / word width) and DiagPoint called (A0 board, A2 copy, A3 ConfigDev, A5 ExpansionBase, A6 ExecBase); without room:
  sleep (CDF_SHUTUP); NOSHUTUP board without room: chain blocked, without post-configuration (deliberate difference: the
  1.3 would do it at address -1). The 25 LVOs are implemented (Read/WriteExpansionByte, ReadExpansionRom,
  ConfigBoard/Chain, Alloc/FreeExpansionMem, Alloc/FreeBoardMem, RemConfigDev, bindings, MakeDosNode, AddDosNode:
  DOS list if dos.library is there, otherwise BootNode in eb_MountList). exec: chip at pri -10, MemHeaders named
  "Fast Memory" (slow RAM) and "Chip Memory" as in 1.3. The spec's vectors reproduced (probe
  `tests/cfgdev.s`, FS-UAE): 64K/$E9, 256K/$EC, 2 MB, 8 MB (with and without slow RAM), 1 MB + 4 MB ($600000), 8 MB
  + 1 MB (sleep, $FF000000). UAE disk board: configured at $E90000, DiagArea copied and executed, but no
  ConfigDev at $F00000 nor DH0: (to be investigated: scan of residents outside the ROM / BootPoint). Slow RAM and
  chip bounds different from 1.3 (our exec's own layout, outside autoconfig).
  (27) **timer.device: MICROHZ on CIA-A timer B** (spec `docs/analysis/timer-v34.md`, analysis agent, reviewed;
  ROM addresses removed). The init takes bit 1 of ciaa.resource (AddICRVector): MICROHZ is served at level 2,
  like 1.3. No CIA-B timer is programmed in production any more: a game that hijacks $78 without chaining (Monkey
  Island's music) no longer breaks delays (probe `tests/timerprobe.s`, test HJ6: MICROHZ 0.5 s intact). The dev ROM
  keeps a level-6 proof source (CIA-B timer A, m7_int6_probe) for M7d/M7e. Additions: AddTime / SubTime /
  CmpTime (LVO -42/-48/-54, exact 1.3 semantics), AbortIO returns -1 when not queued, Open sets io_Unit (0/1) and refuses
  unit >= 2 (IOERR_OPENFAIL; before, a VBLANK open fell into MICROHZ), Close resets io_Device/io_Unit to -1,
  VBLANK completed at the k-th VBLANK (k = max(1, ⌈T/20 ms⌉)), strictly increasing time (+1 µs per read within a
  frame, reset by SETSYSTIME). Interrupt fixes found along the way: INTREQ PORTS/EXTER acknowledged
  BEFORE the chain (otherwise a CIA event occurring during servicing was cleared); fallback on VBLANK when the one-shot
  has finished without an interrupt being served (FS-UAE loses the ICR event when its 10-slot "event2" queue overflows:
  the CIA-A IR bit stayed raised and no level-2 interrupt — keyboard included — arrived any more).
  MICROHZ accuracy (measured on 2026-10-26, tests/timerprobe.s, prod ROM, in 64 µs lines): the ~5% deviation under
  load came from the keyboard feeder's ~110 services/s; since (28) the feeder waits on VBLANK. {1,0} = 15,733 lines
  (1.0069 s; real 1.3: 15,820, 1.0125 s, nominal countdown and NTSC constant), {0,100000} = 1,591 (identical to
  1.3), {0,250000} = 3,946-3,951 (1.3: 3,959), even with a `list sys: all` in the background. There remains a fixed overhead
  per request of about 8 lines more than 1.3 (0 µs request: 20 lines against 12). ExecBase's Quantum/Elapsed
  not set.
  (28) **Key repeat and INTUITICKS** (spec `docs/analysis/intuiticks-repeat-v34.md`, analysis agent, reviewed;
  probe `tests/ticks.s`). The feeder (`src/dos/feeder.s`) plays the role of the 1.3 input.device task: it waits one
  frame on VBLANK (no more MICROHZ every 10 ms), sends an IECLASS_TIMER every 5 frames and repeats the
  last key pressed with code < $60 (copy of the event + IEQUALIFIER_REPEAT $0200), first after the delay
  then at input.device's period. Stop: pressing a qualifier (>= $60), releasing the repeated key,
  or qualifier changed ((repeated & $05FF) != (current & $07FF)). Events are timestamped (TR_GETSYSTIME).
  input.device: IND_SETTHRESH / IND_SETPERIOD (12/13, timeval of the request; defaults 0.8 s / 0.1 s); Preferences
  (`pf_keyrpt`) sends KeyRptDelay / KeyRptSpeed there. `kbd_interrupt` now passes ALL events to the feeder
  (releases and qualifiers included); the repeat also drops its character into the cooked ring of the screen
  CLI (`kbd_pushcooked`, under Disable). Intuition: IECLASS_TIMER -> input task -> INTUITICKS to the active window
  only if it requested it and if its previous INTUITICKS has been returned (only one in circulation);
  **ModifyIDCMP** (-150) implemented. Workbench: scroll arrow held without Shift -> INTUITICKS added to the IDCMP,
  one step per INTUITICKS or MOUSEMOVE as long as the arrow is SELECTED, removed at GADGETUP. Proven: "a" held 2 s
  -> ~50 "a", Shift+b -> "BBB…"; a drawer's left arrow held 3 s -> continuous scrolling, stops on release.
  **One input task (2026-11-05).** The feeder no longer has a process (it was priority 4, with its own 4 KB stack):
  `src/dos/feeder.s` exports `fd_init`, `fd_arm` and `fd_service`, called by the intuition input task
  (`it_intask`, priority 20, as the 1.3 input.device task that also runs Intuition). `fd_init` allocates one
  248-byte block (state, timer reply port, two timerequests) and publishes the task in FEED_KTASK/FEED_KMASK;
  `fd_arm`, before each Wait, sends the UNIT_VBLANK request for the next deadline and returns the feeder's signal
  (keyboard interrupt and timer reply share it); `fd_service`, at each turn of the loop before the next ring item,
  collects the timer reply, injects every key waiting in the raw ring, then the due tick and repeat (keys first: a
  release already in the ring stops the repeat). The input handlers therefore run in the input task, at the top of
  its loop, never inside an action; an action that waits (verification, a layer lock held elsewhere) delays the
  keyboard, which stays in the 16-entry raw ring, as a verification freezes input on 1.3. Saves 4,384 bytes;
  stack high-water mark of the shared 4 KB stack 916 bytes over a Workbench session (`docs/MEMORY-USAGE.md` §6.3).
  (29) **InstallClipRegion and clipping of WB icons** (specs `docs/analysis/installclipregion-v34.md` and
  `wb-icon-clipping-v34.md`, analysis agents, reviewed; probe `tests/clipreg.s`). layers.library: **InstallClipRegion**
  (-174, `ly_ClipRegion` +$7E); `lr_clip` replaces the normal list (kept in `_cliprects`) by its ClipRects ∩ C,
  C = ClipRegion, or DamageList (∩ ClipRegion) during BeginUpdate; the hidden parts with a save take the original
  BitMap again (borrowed: drawing into it writes the save, nothing to copy back on removal); empty region -> no
  ClipRect; insufficient memory -> LAYER_CLIPRECTS_LOST. `lr_unclip` undoes it. BeginUpdate/EndUpdate go through these
  two routines (EndUpdate puts back the list reduced to the region); LockLayers undoes the reduced lists at the first level
  (`LayerInfo+$5B`), UnlockLayers rebuilds them at the last: layer operations see the normal lists and the
  region follows the layer. Probe T0-T6: same ClipRects and pixels as the real 1.3 (order of the ClipRects not normative).
  intuition: `it_unclip`/`it_reclip` (layer lock + region removed at the first level, counter per window) around
  the frame, the title bar, system and application gadgets, knobs and text gadgets. Workbench (spec
  §1-§6): no more "whole icon" test; each drawing goes through `wb_updopen`/`wb_updclose` (DamageList replaced by
  the contents rectangle, real damage kept in Window->UserData, BeginUpdate; mode 0 = damage ∩ contents for
  REFRESHWINDOW, only if LAYERREFRESH): an icon straddling the edge is drawn entirely and clipped cleanly, name
  included; only an icon more than 4 × the screen size away is skipped; the click is only taken in the contents. The
  gauge of a disk is drawn outside the update. Difference: icon drawing order = array order (1.3 goes from
  the tail to the head of its list).
  (30) **Requesters** (spec `docs/analysis/intuition-requesters-v34.md`, reviewed; probe `tests/reqtest.s`).
  `src/intuition/request.s`: **Request** (-240: LAYERSMART layer at the LeftEdge/TopEdge corner, interior of a GZZ
  window, clipped to the window, in front of the previous requester otherwise in front of the window; a single layer operation
  when this layer is already frontmost; BackFill background, ReqBorder, ReqText, gadgets in reverse order, ImageBMap if
  PREDRAWN; REQGADGET set; chain, ReqCount, INREQUEST; REQSET), **EndRequest** (-120: removal even when not at the head,
  DeleteLayer, REQCLEAR and INREQUEST cleared at the last one, window repaired), **InitRequester** (-138), **SetDMRequest** /
  **ClearDMRequest** (-258/-48, refused if the DMRequest is displayed). gadgets.s: a requester gadget has the
  requester as its domain and is drawn in its layer (`gad_reqof`, `rq_origin`); during a requester the window's gadgets
  are inert, only those of the most recent one respond (click on its layer); an **ENDGADGET** released on it
  ends it (REQCLEAR every time). screens.s: without NOISYREQ, RAWKEY / MOUSEBUTTONS / MOUSEMOVE / INTUITICKS /
  MENUPICK are swallowed (`wn_post`) and the menus do not open; closing is refused; the layers of the
  requesters follow MoveWindow and depth changes; CloseWindow removes the remaining requesters.
  sysreq.s: **BuildSysRequest** (-360: window with the caller window's title, none if that title is NULL, or
  "System Request" without a window, + NOISYREQ requester, memory in a Remember list in Window->UserData), **FreeSysRequest** (-372), **AutoRequest** built on top (ScreenToFront of its screen).
  **ScreenToFront / ScreenToBack** (-252/-246): head / tail of the screen list, the front screen is displayed.
  Probe: Request ×2, EndRequest not at the head, ENDGADGET, AutoRequest (Amiga-V / Amiga-B, AvailMem identical before /
  after), screens: all conforming; DiskCopy displays its prompt and Cancel ends it. Differences: no DisplayAlert fallback
  (FALSE), SizeWindow does not clip a requester's layer, the gadgets of a PREDRAWN requester are drawn right
  away.
  (31) **Boot on the UAE disk board (DH0:)** (specs `docs/analysis/uae-hd-boot-v34.md` and `uae-int2-v34.md`, analysis
  agents, reviewed). `src/exec/romboot.s`: **romboot.library** (COLDSTART pri -40); at its init, for each CONFIGME
  ConfigDev with a copied DiagArea (valid Diag, CONFIGTIME), the first ROMTag of the copy is initialised (InitResident)
  under ObtainConfigBinding / SetCurrentBinding (under UAE: uaehf.device, which mounts DH0 and enqueues its BootNode
  NT_BOOTNODE in eb_MountList); **RomBoot** (-30) calls the BootPoint of each bootable BootNode (A0 = address,
  A1 = ConfigDev, also at 4(sp), A6 = ExecBase; null BootPoint ignored). strap: bootable DF0: -> DF0: BootNode of
  priority 5 enqueued (`dos_df0bootnode`); otherwise RomBoot once before the insert-disk screen. **dos.library**: its
  ROMTag now has an rt_Init in code (no longer AUTOINIT): on the first call (InitCode) it builds the library, on the
  following ones (UAE BootPoint, which does FindResident then calls rt_Init) it jumps to `boot_dos_start` (rest of the startup,
  no return). `dos_mountlist`: the head of eb_MountList is removed and its DeviceNode becomes the boot
  device (DL_BOOTDEV); the DeviceNodes of the BootNodes are added at the end of di_DevInfo. AddDosNode always
  enqueues its BootNode (also when dos is present, spec §4.2) and, with ADNF_STARTPROC from a process, starts the
  handler at once; nodes added at cold start get theirs from `dos_startmounts` (below), which brings Copperline
  `[[filesys]]` volumes onto the Workbench at boot (2026-11-10). `dos_boot_assigns`: SYS:,
  C:, S:, L:, DEVS:, LIBS:, FONTS: and the current directory on this device; volume node of the DF0: floppy
  created in all cases (our handler does not do it). M7B proof: CIA-A timer A in one-shot (running continuously at
  360 µs, it saturated level 2 as soon as the UAE DiagPoint added its PORTS server; the real 1.3 never arms it
  at boot). Proven (prod ROM, FS-UAE `hard_drive_0`): blank floppy -> DH0 boot, SYS: = hddir:; bootable
  Workbench + DH0 pri 0 -> Workbench on the floppy, DH0 mounted; DH0 pri 5 -> bootblock executed then SYS: = hddir:.
  Differences: exec does not sweep $F00000-$F7FFFF nor the cartridge $1111 jump; dos exists before romboot (1.3 only
  creates it at startup); DF0 does not appear twice (1.3 artefact with a higher-priority board); the Workbench
  only displays the boot disk's icon.
  (32) **trackdisk: end of DMA by interrupt** (`td_dmawait`): with multitasking running, reading and writing
  a track unmask DSKBLK (level 1 exclusive vector, `td_dskblk_int`) and the task waits for SIGF_SINGLE; the
  trackdisk VBlank server wakes it after 1 s without end of DMA (no disk). Before, the DF0: handler (pri 6)
  polled INTREQR during each revolution: no lower-priority task (CLI, applications) got the
  processor as long as the disk was working. At boot (strap): polling unchanged. "Hang" of two
  `list sys: all`: in fact tests/timerprobe.s expected an exact equality of its frame counter, missed as soon as
  the CLI lost the processor for more than one frame; its expectations are now "at least".
  (33) **Full volume** (spec `docs/analysis/disk-full-write-v34.md`, analysis agent, reviewed; probe `tests/diskfull.s`).
  "Intermittent" failure of `join`: 25 joins of 27.5 KB on a free disk are byte-exact; on an almost
  full disk, the file was truncated without displaying anything (only reproduction found; nothing proves that the original
  failure had this cause). The real 1.3 does no better on Join's side (it does not check its writes, returns 0) but dos opens, on each
  Write that fails for lack of space, the "Volume / <name> / is full" requester (Retry / Cancel) and blocks until the
  answer. `dos_rawwrite`: Res1 = -1 and IoErr 221 -> `dos_fullreq` (volume = DLT_VOLUME node of the same handler; fallback
  "?"); Retry resends the packet, Cancel returns -1 (IoErr 221 kept). The system requester is shared with "Please
  insert volume" (`vr_req`). Deferred writes of the BCPL runtime (`dos_bufwrite`): a failing flush makes the
  current write return -1 (before, the failure was swallowed). Proven (ADF jw, 5 × join a b a on an almost full WB):
  three requesters cancelled with the keyboard (Amiga-B), then J5 and FIN as on 1.3; j1-j4 byte-identical,
  j5 = exact beginning (26,352 bytes; 26,344 on 1.3, end-of-block artefact not reproduced).
  Other intermittent failures noted earlier, re-measured on 2026-10-26: dev ROM hang at boot with SysInfo
  (0 out of 20 boots) and DiskCopy's LoadSeg returning 121 (0 out of 18 launches through Duplicate): not reproduced.
- **STEP 10 — PERFORMANCE (CPU, CONSOLE)**: (1) **timer.device MICROHZ in one-shot mode**: CIA-B timer A ran
  continuously (latch 255, ~2,780 INT6/s) even without a request, which cost more than half of the CPU (measurement: `copy ram:x to *`
  9.9 s -> 4.8 s just by slowing this timer down). Now each request keeps its remainder in (seconds, E ticks at
  709,379 Hz); `tm_account` reads the counter (time elapsed since arming), counts down and replies to the expired requests,
  `tm_rearm` arms the one-shot on the nearest deadline (at most `TIMER_CAP` = $FFFF ≈ 92 ms). Called with INT6
  masked from BeginIO (accounting BEFORE adding the new request) and from the ICR vector. Empty queue: timer
  stopped in production; re-armed every `TIMER_IDLE` = 255 ticks in dev (M7a/M7d/M7e proofs). Arming wide matters:
  a cap of 255 made M7L drift by more than 12% (underflow -> re-arm latency not counted). (2) **Buffered BCPL console
  output** (V34 wrch rule): `dos_bufwrite` also buffers interactive FileHandles and flushes them as soon as
  an LF, CR, FF or NUL is written; `rdch` flushes the current output before reading the input again (prompt without a
  newline); the shell's initial console is allocated as a dos FileHandle (`DOS_FH_ALLOC`) to benefit from it.
  Before: one ACTION_WRITE packet per character (~35 ms each). (3) **Text**: fast path generalised (any abscissa,
  glyph shifted over two masked bytes; JAM1 and JAM2). Production ROM measurements (WB disk, without FastFonts):
  `copy ram:x to *` 27 s -> 4.6 s; `type ram:x` (1.4 KB) 68 s -> 9.3 s. SysInfo: 552 Dhrystones, 1.04 × A600 (169
  before) — the "3× below an A500" came from the continuous timer. **ScrollRaster**: middle of the line copied by longs when
  source and destination have the same parity; fast path when one visible ClipRect contains the whole rectangle
  (uncovered window: no more walking of the ClipRects on every line) -> `type` 9.3 -> 6.9 s. One scroll
  of the console still costs ~5 frames (CPU copy): the blitter remains the real solution.
  (4) **Command failures faithful to 1.3** (`sh_report`, shell.s), behaviours recorded by a black-box probe
  on the real KS 1.3 (test startup-sequence, screenshots): command not found -> "Unknown command
  <name>"; file that cannot be loaded (LoadSeg refuses, e.g. V39 hunk $3FD) -> "Unable to load <name>: Error code 121"
  (ERROR_FILE_NOT_OBJECT; "Error code" for lack of C:Fault); in both cases a non-interactive script is
  abandoned without any other message. Return code >= cli_FailLevel in non-interactive mode -> "<name> failed returncode <n>" then
  abandon. Applied to the startup-sequence, to Execute scripts and to the ROM CLI. Remaining difference: the commands' error
  messages ("Error code 205" instead of "object not found": 1.3 gets the text through C:Fault).
- **STEP 10 (CONTINUED) — DATES, DISCARD, FASTFONTS**: (1) **system time**: `timer_now`/`timer_setnow` (timer.s),
  real `DateStamp` (dos_now: days/minutes/ticks since 1-1-1978, copy in the RootNode's rn_Time); BCPL globals
  **128 setdatstamp** (TR_SETSYSTIME) and **126 compstamp** (spec bcpl-runtime-v34.md §8.4): `C:Date` sets and reads
  the time. (2) **OFS dates** (`ow_stamp`/`ow_touch`): header dated at creation and when closing a written file,
  parent directory when adding / deleting an entry, root: modification + last alteration of the disk.
  (3) **AutoRequest** (`src/intuition/sysreq.s`, LVO -348): "System Request" window, PrintIText body, positive /
  negative gadgets sized to their text, answer by GADGETUP or IDCMP flags. (4) **Workbench Discard**:
  confirmation, recursive deletion of a drawer (`wb_rmtree`) and of the ".info", drawer re-read (`wb_reload`). Proven
  with the mouse on a copy of the WB disk (Empty drawer) and read back by xdftool. (5) **BltTemplate** (graphics -36):
  one-plane template with the current pens and mode, clipped by the ClipRects — FastFonts (the WB startup's C:FF) draws
  all its text through it: with a real SetFunction, the WB's text was invisible (spec `docs/analysis/fastfonts-ff.md`).
  LockLayerRom/UnlockLayerRom ignore a null layer. Finding: `list df0:` ~1 min for 26 entries (slowness, not a
  hang) — to be measured with the production ROM.
- **APPLICATION GADGETS (intuition)** (`src/intuition/gadgets.s`): the `wd_FirstGadget` list (taken over from
  `nw_FirstGadget`) is drawn with the window frame (Border through DrawBorder or Image, IntuiText, GADGHCOMP/GADGHBOX
  highlighting by inversion, SelectRender in GADGHIMAGE); GRELRIGHT/GRELBOTTOM/GRELWIDTH/GRELHEIGHT
  positions/sizes. Left button on an active gadget (neither SYSGADGET nor GADGDISABLED): selection (toggle in TOGGLESELECT),
  GADGETDOWN if GADGIMMEDIATE; release: deselection, GADGETUP if RELVERIFY and the pointer is still over it;
  `im_IAddress` = the gadget (`wn_sendgad`); no MOUSEBUTTONS for a click taken by a gadget. LVOs: AddGadget,
  AddGList, RemoveGadget, RemoveGList, RefreshGadgets, RefreshGList, OnGadget, OffGadget, DrawBorder. Limits: all
  handled as buttons (no PROP/STRGADGET), no ghost pattern for a disabled gadget, highlighting not tracked
  while dragging. Proof: click on SysInfo's SPEED → speed test run (prod ROM: 68000 7.09 MHz,
  169 Dhrystones, Chip 0.32 × A600 — performance gap to be studied).
  Analysis specs: `docs/analysis/setpatch-138.md`, `docs/analysis/sysinfo-44.md`. Bench: `tests/adf_suite.sh`
  (boot of each ADF of `assets/test_adf/`, writable copies, summary + captures).
- **STEP 10 (IN PROGRESS) — FLOPPY WRITING**: (1) **trackdisk**: CMD_WRITE into the track cache (partially
  covered track read first), TD_FORMAT, CMD_UPDATE/CLEAR, TD_MOTOR/PROTSTATUS/CHANGENUM/CHANGESTATE/
  GETNUMTRACKS; AmigaDOS MFM encoding (gap 700 bytes + 11 sectors of 1088 bytes, header/data odd then even, XOR
  sums, clock bits); write DMA with precompensation from cylinder 40 on; refusal if /WPRO. (2) **OFS
  writing** (`src/dos/ofswrite.s`): single context (`DOS_OWCTX`; since DF1: one per handler, `HC_OWCTX`), bitmap kept in memory (refusal if bm_flag invalid),
  allocation starting from the root, file/directory creation (hash chain, replacement of an existing
  file), deletion (empty directory required), renaming/moving (return to the origin if the destination fails),
  protection, comment, disk information; write stream per handle (data blocks type 8, tables filled
  from the end, T_LIST extensions beyond 72 blocks). (3) **DF0: handler**: FINDOUTPUT/FINDUPDATE, WRITE, END
  of a write state, DELETE_OBJECT, RENAME_OBJECT, CREATE_DIR, SET_PROTECT, SET_COMMENT, INFO/DISK_INFO.
  (4) **dos**: DupLock, Info, SetComment, SetProtection. Proven under FS-UAE (`writable_floppy_images`) and read back on
  the host by `xdftool`: makedir, `echo >fichier`, copy (byte-identical), join (file > 72 blocks), rename,
  protect, filenote, delete. **Open**: an intermittent failure of `join` to DF0: (1 time, then 23/23 successful;
  symptom consistent with a trackdisk write refused in the middle of a packet), `list` blocked on a written directory
  (DateStamp always returns 0), header dates not set.
- **STEP 9 (CONTINUED) — CLI, CONSOLES, ICONS**: (1) **ROM CLI** (`src/dos/shell.s`, `rcli_*`): segment in BCPL format (global 1 = `start(pkt)`) set as `rn_ConsoleSegment` and as entry 4 of the initial CLI's segarray; contract §13.6/§13.7 of the analysis: cleared CLI with its 4 buffers (including cli_CommandFile) stored in pr_CLI, BCPL call of the packet's init with **A0 = 0**, `r > 0` called with pr_Result2, cli_Interactive computed (recomputed at the end of a script), remembered output reselected at each round, prompt `%N`, character-by-character reading of cli_CurrentInput (BCPL buffer then Read), end of a background CLI according to r (Run: closing of the streams; Execute: bits 0/1 then returnpkt), freeing of cli_CommandDir, of the current directory and of the slot. Run, Execute() and NewCLI work without a "CLI" resident. (2) **Initial shell**: redirections `<nom` / `>nom` (arguments injected into the redirected input, "Can't open"), Execute scripts (`sh_runscript`: cli_CurrentInput followed to its end, temporary file deleted), pr_ConsoleTask = initial console (`*` output of the background CLIs), Forbid around commands reserved for the dev ROM. (3) **DOS nodes** CON, RAW (ROM handler `src/dos/conwin.s`, one process and one window per Open, line editing in CON, raw in RAW, asynchronous console reading, READ/WRITE/END/WAIT_CHAR/SCREEN_MODE/DISK_INFO), SER, PAR, PRT (the disk's `L:PORT-HANDLER`), shared GV of the initial CLI. (4) **console.device**: list of open units, keys served to the unit of the active window (otherwise head of the queue); the initial console only takes the keyboard ring if its window is active. (5) **intuition**: ReportMouse, MOUSEMOVE (a pending message is updated, not duplicated), SELECTUP sent to the active window. (6) **Workbench**: draggable icons (XOR ghost frame, position updated in memory, window redrawn). (7) **layers**: a visible ClipRect that stayed in place and is partly uncovered is copied directly from the saves to the screen (closing a drawer ≈ 0.5-1 s in production instead of 1.5-2 s). **Honest scope**: no floppy writing (Rename, Discard, Snapshot impossible), no `>>`, VSprites not displayed, Info not done.
- **WORKBENCH 1.3.3 — STEP 6: WORKBENCH SCREEN AND VISIBLE WINDOWS**: (1) **graphics.library** — CPU drawing primitives in a RastPort (`src/graphics/draw.s`: SetAPen/SetBPen/SetDrMd/Move/Draw (Bresenham)/WritePixel/RectFill/SetRast/Text/TextLength/SetFont/InitRastPort/InitBitMap/vertical ScrollRaster), without layers.library: if `rp_Layer` is set, its bounds give the offset AND the clipping; single 8x8 font (font8x8, hand-authored); fast paths (byte-aligned JAM2 Text: direct writing; RectFill/ScrollRaster: full bytes in a tight loop, only the edges masked); complete V34 vector table (106); generic `MakeVPort` (HIRES 640 window, low resolution 320 or overscan 352x272, height = DHeight, modulo = BytesPerRow − bytes read), reuse of the copper lists (vp_DspIns, v_LOFCprList), `FreeVPortCopLists` (−540). (2) **intuition.library** (`src/intuition/screens.s`) — `OpenScreen`/`CloseScreen` (V34 Screen struct of 346 bytes + private RasInfo/ColorMap/palette extension, chip planes, title bar and depth gadgets drawn, 1.3 preferences palette), `OpenWorkBench` (640x256, 2 planes, HIRES), `GetScreenData` (−426), front screen displayed through `ib_ViewLord`; real `OpenWindow`/`CloseWindow` (window brought back into the screen, borders according to the flags, own RastPort + pseudo-layer at the window bounds, frame/title bar/gadgets drawn, window active; CloseWindow clears its area); table extended to the V34 set (−468); GfxBase kept at init (`IB_GFXBASE`). (3) **console.device** — a unit opened on a window receives a **ConUnit** (devices/conunit.h: cu_Window, cursor, bounds) and renders its text in the window's RastPort: printable runs through Text, automatic line wrap, scrolling through ScrollRaster, BS/TAB/LF/VT/FF/CR, IND/NEL/RI, ESC c, CSI A-F/H/f/J/K/L/M/m/SPACE p (CSI P = clear to end of line, without shifting), orange cursor by complement; `io_Length = -1` (NUL-terminated string). (4) **dos** — `Open("*")` targets `pr_ConsoleTask`; non-zero dp_Res1 = success; **packets aligned on a long** (`dos_sendpkt` and starthandler's startup packet: a BCPL handler receives the packet as a BPTR — on a word-aligned C stack, the packet was truncated by 2 bytes and the reply went off into the weeds); `fl_Volume` of DF0: locks = volume node (`DL_VOLUME`, otherwise CD rebuilt the volume name from address 0). (5) **BCPL** — globals 105 consoletask / 106 filesystemtask; qpkt sets `message.ln_Name := packet`. (6) **workbench.task** opens the Workbench screen (`OpenWorkBench`). Proofs (FS-UAE, copies of the WB 1.3.3 ADF, production ROM): `copy … to newcon:0/0/640/100/Test` displays the "Test" window with StartupII scrolling; `NewShell NEWCON:0/11/640/150/AmigaShell FROM s:Demo` opens the AmigaShell window on the Workbench screen, runs `echo` and `dir c:` (two columns, scrolling), prompt "2.Workbench1.3:c>"; a command typed on the **real emulated keyboard** (xdotool) is displayed in the window and runs. **Honest scope**: no layers.library (no overlapping nor refreshing of windows, no moving/resizing, no IDCMP), no visible mouse pointer, a single font, no Workbench desktop (icons); the fallback serial shell (E2) also reads the keyboard after the end of the initial CLI.
- **DF1: — EXTERNAL DRIVE (trackdisk unit 1)** (2026-10-30, branch `feature/df1-support`): (1) **trackdisk**
  (`src/exec/trackdisk.s`): real units in the device base (`TDU_*`, 16 bytes each at base+34: cache-key high byte,
  CIA-B PRB value with the drive's select line low, motor latch, head position, idle count, change counter); every
  PRB write is derived from the unit (no more hard-wired SEL0 values); `Open` fails with `TDERR_BadDriveType` when
  disk.resource's identifier for DF1-3 is not `DRT_AMIGA` (DF0 always present); `io_Unit = 0` (internal FindName
  callers) = DF0. **One access at a time**: every `BeginIO` (run in the caller's task) holds the device's
  SignalSemaphore and publishes the unit in `TD_CUNIT` ($600); `td_disk_present` (insert-disk watch) takes it too.
  The 8-slot decoded-track cache is shared, keyed `unit << 8 | track`; `CMD_CLEAR`/a disk change drop and
  `CMD_UPDATE` writes only the unit's slots; an evicted dirty slot of another drive is written on that drive
  (`TD_BASEP` $750 -> its unit) after a `/CHNG` check, so a swapped disk never receives stale tracks. The VBlank
  server turns each idle motor off. (2) **file-handler** (`src/dos/handler.s`, `dos_handler`): one process per
  drive; its context goes into `tc_UserData` and holds the trackdisk request opened on the unit read from the
  FileSysStartupMsg of the DeviceNode whose `dn_Task` is its port, the mounted volume (`HC_VOLUME`, replaces the
  global `DL_VOLUME`) and the write context (`HC_OWCTX`, replaces `DOS_OWCTX`). `ofs_read_block` and ofswrite take
  `io_Unit` from that context (tasks that are not handlers read DF0). (3) **boot** (`src/exec/boot.s`):
  `fl_node` builds the "DFn" DeviceNodes; `mount_dfn` creates one handler per further drive ("dos.handler.dfN") and
  links "DF1"-"DF3" after DF0:, in unit order, for each unit with `GetUnitID(n) == DRT_AMIGA` (2026-11-09; before,
  DF1 only). `DOS_FSPORT` stays the DF0: port (default handler).
  Proven under Copperline 1.0.1 (A500, 512K chip, prod ROM): WB 1.3.3 in DF0 + Extras in DF1 -> RAM DISK,
  Extras 1.3, Workbench1.3 icons (293624 free); 1 drive -> unchanged desktop (301496 free, baseline 301584); DF1 empty
  at boot then Extras inserted at 75 s -> icon appears. Not supported:
  two disks with the same name and date in two drives. DF2:/DF3: checked under Amiberry (`-s nr_floppies=4`): four
  volumes on the Workbench.
- **TRACKDISK — FLOPPY READING ×5** (`src/exec/trackdisk.s`, `TD_*` constants from `exec.i`): (1) **motor kept on**: a read leaves the DF0 motor on (`TD_MOTORON`; per unit since DF1: `TDU_MOTOR`); the next one skips the spin-up; a VBlank server (`td_motor_server`, `TD_VBLINT`) turns it off after 2 s of inactivity (`TD_MOTORIDLE`, counter `TD_MOTORCNT`, never during an access: `TD_BUSY`); `td_check_change` preserves the motor state. (2) **seek at the drive's timings**: 3 ms between two steps (`TD_STEPWAIT`), 18 ms of settling after the last one (`TD_SETTLE`), instead of very wide delays. (3) **LRU cache of 8 decoded tracks** (`TD_NCACHE` × 5632 bytes in `MEMF_PUBLIC`, slot per track `TD_CTRK`, age `TD_CAGE`/`TD_CTICK`; fallback to 1 slot if memory is short; flushed on `/CHNG`): replaces the single-track cache — the OFS FAT (root, bitmap, headers, chains) kept coming back to the same tracks. Measurement, complete WB 1.3.3 boot (FS-UAE, real time): SetPatch 78 s → 12 s, end of startup-sequence > 400 s → 87 s; physical reads 222 → 103 (58 distinct tracks; 16 slots: 83 s, marginal gain). Non-regression: complete GREEN with and without slow RAM, AUX:/NEWCON:/PIPE:/handlers, WB boot, Holiday Lemmings up to the menu.
- **Read-only OFS (D1) DONE** (`src/dos/ofs.s` + `ofs.i`): `ofs_read_file` reads a file by name from DF0: (root → hash → header → data block chain) via trackdisk `CMD_READ`. OFS format locked empirically. Serial marker **D1** (size 1024 + markers @0/@488/@976); RED `OFS_NO_DATACHAIN` (size 488). INTERNAL machinery (no packets).
- **OFS subdirectories DONE**: `ofs_read_file` now takes a '/'-separated PATH. `ofs_split` splits component by component; `ofs_dir_lookup(dir, comp)` hashes+walks the chain of the CURRENT directory (intermediate USERDIR = sectype 2 → becomes the next directory; last component = file, sectype -3). `ht_size`: read from the block for the root (72), but USERDIRs leave long[3]=0 (measured) → fallback `OFS_HTDEF`=72. The single-component lookups (kickslop/D3DTest/e3cmd) go through the same driver (last=1, root) = non-reg. The shell opens "s/startup-sequence" (the ADF's `s/` subdirectory). Markers **F1BOOTOK**+**E3 CMD RAN OK** now sourced from the subdirectory; RED `OFS_NO_SUBDIR` ('/' = normal char → path looked up in the root → not found → F1BOOTOK/E3 absent, D1/E2 SHELL READY intact).
- **LoadSeg (D2) DONE** (`src/dos/loadseg.s`): `dos_loadseg`/`dos_unloadseg` load a hunk executable from the OFS, apply the relocations (RELOC32 $3EC) and build the BPTR seglist. Hunk format locked empirically. Serial marker **D2LOADSEG** (emitted by the loaded+relocated code); RED `D2_NO_RELOC`. INTERNAL machinery.
- **dos packets / process / handler (D3) COMPLETE** (`src/dos/process.s`, `handler.s`, `dos_lib.s`, `loadseg.s`, `dospkt.i`): **D3a** `proc_create` (Process = Task + embedded `pr_MsgPort` @0x5C; port initialised by the parent, reserved sigbit `DOS_PORTSIG`=8) + packet round-trip (marker **D3A**, RED `D3A_NO_REPLY`); **D3b** DF0: file-handler process `dos_handler_df0` serving `ACTION_FINDINPUT`/`READ`/`END` via `ofs_read_file`, + helper `dos_sendpkt` (no public DoPkt in V34) (marker **D3B**, RED `D3B_NO_READ`); **D3c** user-facing `dos.library` `Open`(-30)/`Read`(-42)/`Close`(-36) via packets — resolves the handler through `DosInfo.di_DevInfo`→`DeviceNode`→`dn_Task`, called from a client process (marker **D3C**, RED `D3C_NO_FHTYPE`); **D3d** running a command loaded *through dos*: `ls_load_hunks` (extracted from `dos_loadseg`) parses a buffer read via `Open`/`Read` (packets→handler→OFS), relocates, then `JSR` to the seglist — the whole dos chain exercised end to end (marker **D3D**, RED `D3D_NO_RUN`). Processes proven in the scheduled phase (created with the demo tasks). **cylinder-tracking** delivered → fast reads (WAIT=90).
- **dos.library `LoadSeg`(-150)/`UnLoadSeg`(-156) through the real LVO vectors DONE** (`src/dos/dos_lib.s`): `dos_fn_loadseg(name d1)` → BPTR seglist | 0 opens the file via the real `Open`(-30, MODE_OLDFILE), reads it WHOLE via the real `Read`(-42, loop until EOF — the file-handler is sequential) into an AllocMem'd buffer, parses it via `ls_load_hunks` (hunks + RELOC32 relocations → BPTR seglist), closes via `Close`(-36), frees the buffer. `dos_fn_unloadseg(seglist d1)` → `dos_unloadseg`. Vectors 25/26 of the jump table are wired (M6D = canary: DateStamp -192 stays at vector 32 → the table has not slipped). Proof **D3E LOADSEG LVO OK**: a client process `d3e_client` loads "D3DTest" via `jsr DOS_LVO_LOADSEG(a6)` → non-null seglist (opened+read+parsed+relocated through the real LVO path) → `UnLoadSeg`. `d3d_client` (inline Open/Read/ls_load_hunks load) REMAINS the baseline independent of the layer below; RED `LOADSEG_LVO_UNWIRED` (vector -150 → dos_null) → D3E absent, **D3D baseline intact** → isolates the wiring of the LVO vector. **Scope (see Lemmings)**: loads OUR hunk executables through the real LVO path; whole-file buffered (≤ 16 KB, no streaming), DF0: OFS handler only → NOT enough to run commercial software (missing `Lock`/`Seek`/`Examine`/`Write`, `expansion.library`, streaming, and our boot.s is a dev harness, not a production reset path). `sh_exec_cmd` (shell E3) keeps its inline load (not touched so as not to risk E3/F1/F2b; DRY refactor to LoadSeg = possible follow-up).
- **Interactive CLI on serial (E) IN PROGRESS** (`src/dos/conhandler.s`): **E1** serial-console handler `con_handler` — process serving `FINDINPUT`(open)/`WRITE`(emits on serial, bounded TBE poll)/`READ`(reads a line from RX with echo)/`END`, same shape as `dos_handler_df0`. It is the **console.device substitute**: the CLI does all its IO via DOS FileHandles (DOS packets → this handler), never directly on `SERDAT` — in the Real bootstrap (F) we replace this handler by a real console.device without touching the shell. READ blocks cleanly via polling on a **timer.device MICROHZ** tick (BeginIO `TR_ADDREQUEST` + Wait, `task_timer` precedent) — no busy-poll (COOP-safe), no level-5 RBF interrupt (deferred to F). Global port `DOS_CONPORT`. Marker **E1 CON WRITE OK** (RED `E1_NO_WRITE`) proven in the 4 standard scenarios; **READ** proven in the interactive harness (`tests/boot_test_interactive.sh` injects into `ser_cap` → Paula RX via `SERDATR` bit 14 RBF): "hello" injected → "E1 CON READ=hello". **E2** shell `shell_main` (`src/dos/shell.s`): opens the console, banner **E2 SHELL READY**, prompt loop `> ` → read line → parse 1st word → dispatch builtins (`ver` → "E2 SHELL ver OK"; `echo <args>` → re-emits) otherwise `?`. Replaces the E1 proof client as the only consumer of the console. RED `E2_NO_DISPATCH` (everything → `?`). **E3** the "unknown command" branch null-terminates the 1st word and calls `sh_exec_cmd` (OpenLibrary dos → Open/Read of the name from DF0: → `ls_load_hunks` → reloc → `JSR` → UnLoadSeg) — same stack as D3d but triggered by the TYPED NAME; if not found → `?`. Typed command "e3cmd" → **E3 CMD RAN OK** (loaded from disk via dos + run). RED `E3_NO_EXEC` (loaded but not run). **Interactive CLI reached**: prompt, typed commands, builtins + external commands from the disk.
- **Real bootstrap (F) IN PROGRESS**: **F1** the Initial CLI is now created BY THE BOOT PATH — `shell_main` is no longer created unconditionally in `setup_demo_tasks` but in the `.m6r_booted` branch of boot.s, AFTER `strap_boot` and ONLY if a bootable disk is present (the F vs "E4" line = the gating). On a non-bootable disk → M6R insert-disk, no Initial CLI. The shell first runs `sh_run_startup` (Open/Read "s/startup-sequence" in the OFS `s/` subdirectory via dos — subdirectory traversal, see above — then `sh_dispatch_line` on each line: builtins + external commands, empty/`;` ignored) BEFORE the interactive prompt. Markers **F1BOOTOK** (echo from the script) + **E3 CMD RAN OK** (e3cmd launched by the script). RED `F1_NO_STARTUP` (CLI created but script skipped). **F2a** CIA-A keyboard reception+decoding (`src/exec/keyboard.s`): `kbd_selftest` called very early at boot (IRQs masked -> no race with the `cia_wrapper`), bounded poll of CIA-A (ICR bit 3 = SP), reads SDR, decodes `NOT(ROR.b #1, brut)`, handshake (CRA bit 6 pulse ~75us), collects the emulated keyboard's power-up stream ($FD initiate + $FE terminate) -> **F2 KBD OK**. Proven WITHOUT an injector (the emulated keyboard sends its power-up sequence at reset; preliminary spike confirmed). RED `F2A_NO_HANDSHAKE`. **F2b** LIVE interrupt-driven keyboard driver: `kbd_install` (after M7B) does `OpenResource` "ciaa.resource" + `AddICRVector(bit 3 = SP)` → `kbd_interrupt`, then re-enables PORTS/INT2 (turned off after the M7B demo); `ciaa_server` (still on the PORTS chain) acknowledges the ICR and routes bit 3 to `kbd_interrupt`. `kbd_interrupt` decodes (F2a), mandatory handshake, ignores key-ups (bit 7), maps keycode→ASCII (**minimal US keymap**, checked against the keycodes measured under FS-UAE: v=$34 e=$12 r=$13 Return=$44 space=$40) and pushes into a **lock-free SPSC ring** (`KBD_RING`/`KBD_HEAD`/`KBD_TAIL` in low RAM; producer = INT2, writes the data BEFORE advancing `KBD_TAIL`). `con_handler` READ drains this ring via `con_ring_get` (consumer, advances `KBD_HEAD`) IN ADDITION to the serial RBF → the CLI is driven by the **real keyboard**, without masking (SPSC). Marker **F2B KBD OK** (install OK). **E2E** proof: `xdotool key v e r Return` (XTEST on the FS-UAE window under Xvfb — not `--window`/XSendEvent which SDL ignores; injection + keycodes recorded by a preliminary spike) → echo "ver" + **E2 SHELL ver OK**; harness `tests/boot_test_kbd.sh`. RED `F2B_NO_FEED` (handler decodes but does not push into the ring → "E2 SHELL ver OK" absent, "F2 KBD OK"/"F2B KBD OK" intact → keyboard→console wiring load-bearing). GREEN+NODISK+COOP, 0 FAILED. **Coming up**: real console.device (screen rendering; plug the keyboard into it via input.device), disk-validator, Intuition requesters, complete keymap (keymap.resource, + AZERTY variant). In F we will replace the serial-console handler by a console.device WITHOUT touching the shell (IO already goes through DOS FileHandles). D3 = architectural core reached; D prerequisites delivered (M6z/D1/D2).
- **console.device WRITE (#3a) DONE** (`src/exec/console.s` + `src/graphics/font8x8.s`): AUTOINIT resident device NT_DEVICE pri 20. `initfunc` allocates a 1-plane bitplane (chip RAM). `BeginIO`/`CMD_WRITE` interprets the stream via `con_putglyph`: printable → **8x8 glyph blitter** (synchronous CPU copy of 8 bytes from `font8x8` into the bitplane at `cury*stride+curx`) + column advance; CR → col 0; LF/wrap → line +8 (clamped, no scroll). graphics.library has no `Text()` → rendering here. **HAND-AUTHORED font** (`tests/mk_font8x8.py` → `font8x8.s`, public domain, 96 glyphs 0x20-0x7F) — NEVER the ROM topaz (clean-room trap). Headless **READBACK** proof: CMD_WRITE of a known string then read-back of each bitplane cell compared with the expected glyph → **CONSOLE WRITE OK** (validates the address math + the font, without display/Xvfb); RED `CON_NO_BLIT` (blit skipped → mismatch → absent). **On-screen (visual) rendering deferred**: `gfx_text_display` (Copper on the bitplane via the M6S pipeline) exists but FS-UAE/Xvfb does not display the Amiga framebuffer in a capturable X window (capture of the M6S kitten identical) → pixel verification not viable in headless CI; correctness proven by readback.
- **console.device READ via input.device (#3b) DONE** (`src/exec/console.s`): `console.device` registers at init a handler on **input.device** (`IND_ADDHANDLER`, `console_input_handler`, struct `CONB_INT` in the base). Each RAWKEY key-down received via the input.device chain is cooked keycode→ASCII (reuses F2b's `kbd_keymap`) and pushed into a **read buffer** (`CONB_RBUF` ring); `CMD_READ` serves it back. console.device is therefore the REAL `IND_ADDHANDLER` consumer that makes chain #2 load-bearing. Marker **CONSOLE READ=v** (IND_WRITEEVENT of a RAWKEY $34 through the public path → console handler → cook → read buffer → CMD_READ); RED `CON_NO_READBUF` (cooks without buffering → CMD_READ empty → absent). The keyboard→input.device feeder (from a task) = F integration (the keyboard already reaches the ROM in F2b, WRITEEVENT propagates in #2).
- **Clickable Intuition "insert disk" requester DONE** (`src/intuition/requester.s`): Requester struct + Gadget struct (NDK layout); `req_hittest(x,y)` = hit-test of the gadget's absolute box; `req_input_handler` on input.device → LEFT BUTTON click (IECLASS_RAWMOUSE/IECODE_LBUTTON) hit-tested → sets `REQ_HIT`; `req_draw` renders border + text "INSERT DISK"/"RETRY" via `font8x8` into a bitplane. Markers **REQUESTER DRAWN OK** (readback border+glyph 'I') / **REQUESTER CLICK OK** (RAWMOUSE INSIDE→hit, OUTSIDE→miss via IND_WRITEEVENT); RED `REQ_NO_HITTEST`. Click proof = public IND_WRITEEVENT path, same chain as console.device. Hardware mouse + live M6R wiring now DONE (gameport.device entry below).
- **gameport.device (hardware mouse) + live M6R wiring DONE** (`src/exec/gameport.s` + `src/intuition/pointer.s`): AUTOINIT resident device NT_DEVICE pri 60. Mouse not observable headless (RELATIVE JOY0DAT deltas + no injectable movement + invisible framebuffer) → we FACTOR OUT the pure logic of the hardware shim. **`gp_delta8(cur,prev)`**: signed delta with 8-bit wraparound (`sub.b`+`ext.w` — the JOY0DAT quadrature counters wrap). **`gp_poll(JOY0DAT, CIAA_PRA)`**: pure logic — dx/dy via gp_delta8, edge detection of the left button (CIAA PRA bit 6, active-low), and if movement/edge → InputEvent RAWMOUSE ($68 down / $E8 up / $FF movement) injected into input.device via `IND_WRITEEVENT` (keyboard feeder pattern; no input.task — documented deviation). **`gp_vblank_server`**: thin hardware shim (reads the real registers → gp_poll), registered by `gp_install` on the VERTB chain of the running system (persistent LIVE wiring, counterpart of the keyboard feeder); `GP_PREV_JOY` primed with the current reading (avoids the frame-1 glitch). **`pointer_input_handler`** (intuition, pri 50 > requester 0): accumulates the RELATIVE deltas into an ABSOLUTE position `PTR_X/PTR_Y` clamped to the screen and rewrites ie_X/ie_Y → the `req_input_handler` (pri 0, UNCHANGED) hit-tests in absolute terms = the live M6R wiring. Proofs: **GAMEPORT OK** (gp_delta8 wraparound + button edge + event captured by a handler, via IND_WRITEEVENT); **M6R LIVE OK** (relative RAWMOUSE deltas → accumulator → clamped absolute position → gadget hit-test: on the gadget→hit, outside→miss); **GP VBLANK LIVE OK** (gp_vblank_server runs on the REAL VBlanks of the running system: GP_POLLS advances). REDs: `GP_NO_WRAP` (word sub without sign-extend → wrong delta at wrap → GAMEPORT OK absent), `GP_NO_EDGE` (event on every held poll → edge counter 2→3 → GAMEPORT OK absent), `PTR_NO_CLAMP` (no clipping → position off screen → hit-test misses → M6R LIVE OK absent). Headless JOY0DAT static → the live server injects nothing (prev primed = current) → inert with respect to M7 (non-reg M7A/M7E/M7F/M7G + E3 CMD RAN OK/F1BOOTOK confirmed, 0 FAILED). RIGHT button (POTINP) and real click on a displayed screen deferred (unverifiable headless; waiting for a real display).
- **Shell screen swap (F integration, item 2) DONE** (`src/dos/conhandler.s`, gated by `SHELL_ON_SCREEN`): achieved by GATING con_handler (no new handler nor repointing; `DOS_CONPORT` stays con_handler, which becomes the SCREEN handler). Flag=1: WRITE renders the buffer via `console.device CMD_WRITE` (#3a rendering) **+ unconditional serial mirror** (proof channel); READ sources `console.device CMD_READ` (keyboard via feeder→input.device→console.device) instead of `KBD_RING`, with screen+serial echo + line discipline (helpers `con_scr_read`/`con_scr_emit`, state `CS_CONBASE`/`CS_CONIO`). Shell binary INTACT. Proofs: GREEN (SHELL_ON_SCREEN=1) "ver" typed → **E2 SHELL ver OK** (shell driven by the keyboard via the new path); RED (+FEEDER_NO_WRITEEVENT) → input cut → E2 SHELL ver OK absent, E3 CMD RAN OK present (discriminates the input path); flag off → serial con_handler unchanged. Screen ROM: `make kick` with `SHELL_ON_SCREEN=1`.
- **Keyboard feeder → input.device (F integration, item 1) DONE** (`src/dos/feeder.s`): process (COOP poll every frame, timer.device VBLANK since step 10 (28); IECLASS_TIMER tick and key repeat) that drains the **RAW ring** `KBD_FEEDRING` (fed by `kbd_interrupt` via a raw tap at the SAME point as the cooked push → snapshot `(KBD_QUAL<<8 | keycode)`, a single qualifier authority) and injects each keystroke as a RAWKEY InputEvent into input.device (`IND_WRITEEVENT`) → input.device = single source of the keyboard, `console_input_handler` cooks. Two transitional rings (cooked `KBD_RING`+serial con_handler remain the shell's path until the swap). Self-test (ifeq `SHELL_ON_SCREEN`): reads console.device CMD_READ and emits **FEEDER OK=<char>**; proven by 'v'→`FEEDER OK=v` and **Shift+v→`FEEDER OK=V`** (qualifier snapshot + shift cook); RED `FEEDER_NO_WRITEEVENT`. Timer poll (no Signal from the CIA ICR).
- **keymap.resource + cook + AZERTY ROM (#5) DONE** (`src/exec/keymap.s` + `src/exec/keymapdata.s`): resident `keymap.resource` (direct-init pri 100, `MakeLibrary` + jump table `SetKeyMapDefault`/`AskKeyMapDefault`) holds the default keymap (US QWERTY, or FR AZERTY if `KEYMAP_AZERTY=1`) and publishes `KM_RESBASE`. `kbd_cook(keycode, qualifiers)→ASCII`: SHIFT (`_hi` table), CAPS (upper-case letters), CTRL (char&$1F). **HAND-AUTHORED** tables (`tests/mk_keymaps.py`→`keymapdata.s`, `km_us_lo/hi`, `km_fr_lo/hi`, 96 bytes each) — NEVER the ROM. Wired LIVE: `kbd_interrupt` tracks the qualifiers ($60-$67 → `KBD_QUAL`) then cooks via `kbd_cook` (replaces F2b's flat table); `console_input_handler` (#3b) cooks via `kbd_cook(keycode, ie_Qualifier)`. Markers **KEYMAP OK** (US: q/Q/Q, 1/!, ctrl-C=$03) / **KEYMAP AZERTY OK** (same keycodes → a, &/1, é: proves that the table drives); F2b E2E "ver" replayed on both ROMs (live non-reg); RED `KM_NO_SHIFT`. AZERTY ROM: `make kick` with `KEYMAP_AZERTY=1`. Deviation: simplified representation (2 tables + rules) vs complete V34 KeyMap struct (dead keys deferred).
- **OFS disk-validator (#4) DONE** (`src/dos/diskvalidator.s`): `dv_validate` validates the allocation bitmap of DF0: via trackdisk — OFS checksum of the rootblock (Σ 128 longs == 0), sec_type ST_ROOT, `bm_flag`==$FFFFFFFF, OFS checksum of the bitmap block (`bm_pages[0]`), and CONSISTENCY (rootblock 880 marked ALLOCATED bit=0: idx=878 → long[28] bit 14, LSB-first). Offsets/convention (bm_flag@312, bm_pages@316, 1=free/0=allocated) checked on the test ADF. Marker **DISK VALID OK**; RED `DV_CORRUPT` (flip of one byte of the bitmap block → checksum fails → rejection → absent); NODISK → absent. Revalidation (bm_flag=0 → rebuild) deferred. INTERNAL machinery (no packets).
- **Serial emission lock (bench) DONE** (`src/exec/boot.s` `ser_lock`/`ser_unlock`): `ser_puts` had no mutex and several concurrent emitters (d3x proof clients, the shell's `con_handler` WRITE, feeder, loaded binaries e3cmd/d3d) interleaved the markers byte by byte → a GREEN marker could become non-greppable (false GREEN/false red). Fix = mutual exclusion through **Forbid** (no task switch during an emission; no lock byte+spin to avoid deadlock with nested Forbids — Forbid-around-emit is already `task_timer`'s pattern). `ser_lock`/`ser_unlock` (xdef, Forbid/Permit gated by `SCHED_ON` → no-op before multitasking, preserve all registers) are called by ALL the concurrent emitters: `ser_puts`/`ser_puthex`, `con_handler` WRITE, `feeder` fd_selftest, and the loaded binaries through their caller's Forbid (`sh_exec_cmd` for e3cmd/E3, `d3d_client` for D3D) — hence **without regenerating the ADF or editing the test binaries**. Proven by cross-run STABILITY (all markers greppable on every run, where E3/D3B/DOS-IOERR were flaky). The pri 5 of the d3e/d3f clients becomes defence in depth. Note: a finer granularity (lock byte letting the other tasks run during an emission) remains a possible refinement if the Forbid stalls ever become a problem. Since 2026-11-13 `sh_exec_cmd` no longer holds `ser_lock` across a command (REMAINING-WORK A13: a command that never calls exec kept the Forbid and starved every other task); the console WRITE lock is enough for the E3 markers.
- **LoadSeg cap bump 16K → 32K DONE** (`exec.i` `DOS_FILEMAX`, `handler.s`, `dos_lib.s`, `loadseg.s`): the READ cap of an executable was the handler's whole-file buffer (`HND_FILEMAX`) + LoadSeg's (`LS_LOADMAX`), both 16 KB. Raised to a shared `DOS_FILEMAX`=32 KB (2 concurrent buffers = 64 KB transient, safe on the ~500 KB A500 heap). **This is NOT streaming**: the file stays buffered in full; real incremental OFS reading (data block by data block, without a whole-file buffer) was then a deferred DEBT (large blast radius on the proven `ACTION_READ` path — D1/D3B/D3C/D3D/E3/F1 depend on it). **DEBT LIFTED since**: see "REAL OFS streaming" below (the whole-file buffer + the `HND_FILEMAX` cap have disappeared from the handler). Proof **LOADSEG BIG OK**: `tests/loadseg_big.s` = hunk executable > 16 KB (large 24 KB DATA hunk + sentinel `$B16B00B5` at the end + 1 RELOC32), written to the ADF (`bigseg`), loaded by `d3h_client` via `LoadSeg`(-150) + executed → the binary checks the sentinel (so the whole large DATA was read into the segment) and emits the marker. RED `LOADSEG_CAP16K` (re-caps at 16 KB → bigseg truncated at FINDINPUT → sentinel absent → no emission; d3dtest < 16 KB stays OK). Non-reg: D3E/E3/D1/M6Z intact, ADF layout preserved (spanning blocks 10/11 not disturbed).
- **dos.library `Write`(-48) + `Input`(-54) + `Output`(-60) + `CurrentDir`(-126) DONE** (`src/dos/dos_lib.s`): **Write** sends `ACTION_WRITE` to the `fh_Type` port (to con_handler → serial emission; to the read-only OFS → error), mirror of Read. **Input/Output** return ThisTask's `pr_CIS`/`pr_COS` (standard FileHandles). **CurrentDir** sets `pr_CurrentDir` and returns the old one. Vectors 8/9/10/21 wired (DateStamp -192 stays vector 32 = M6D canary). Proof **DOS WRITE OK** (`d3g_client`): CurrentDir round-trip ($1234→0→$1234) + Input (pr_CIS=$5678 read back) + `pr_COS = console FileHandle` (fh_Type=`DOS_CONPORT`) → `Output()` returns this BPTR → `Write(Output(), msg, len)` → **the "DOS WRITE OK" marker is emitted BY the Write itself via con_handler** (proves all 4 at once). RED `DOS_NO_WRITE` (dos_fn_write does not send the packet → nothing emitted).
- **dos.library `IoErr`(-132) + `Seek`(-66) DONE** (`src/dos/dos_lib.s`, `process.s`, `handler.s`): **IoErr** returns ThisTask's `pr_Result2`; wired in `dos_sendpkt`, which now copies `dp_Res2 → pr_Result2` after EACH packet (faithful, a single place); the OFS handler sets `DP_RES2 = ERROR_OBJECT_NOT_FOUND`(205) on an Open not found. **Seek** sends `ACTION_SEEK` to the handler (ARG1=key, ARG2=position, ARG3=mode OFFSET_BEGINNING/-CURRENT/-END) → the handler adjusts `HS_POS` (it buffers the whole file) bounded to [0,size], returns the OLD position. Vectors 11 (-66) + 22 (-132) wired in the jump table (DateStamp -192 stays vector 32). Proof **DOS IOERR SEEK OK** (`d3f_client`, pri 5, emits under Forbid): Open of absent file → 0 + `IoErr`≠0; Open d3dtest → `IoErr`=0; Read 4 → `Seek(0,BEGINNING)` (returns the old pos 4) → Read 4 identical. REDs: `DOS_NO_IOERR` (dos_sendpkt does not propagate dp_Res2 → IoErr=0 after failure), `HND_NO_SEEK` (handler ignores ACTION_SEEK → the 2nd read does not start again from the beginning). **Write(-48) DEFERRED** (advisor): read-only OFS → a file Write would only prove the clean failure; a real Write requires the console wiring (con_handler + Output -60), more than this increment justifies.
- **dos.library `Lock`(-84) + `UnLock`(-90) + `Examine`(-102) + `ExNext`(-108) DONE** (`src/dos/dos_lib.s`, `handler.s`, `ofs.s`, `ofs.i`, `dospkt.i`): locks + OFS directory reading. **Lock** resolves the device (DF0:) for the handler's port, converts the name into a long-aligned BSTR and sends `ACTION_LOCATE_OBJECT`; the handler resolves the path via `ofs_name_to_block` (`xxx:` prefix ignored, empty/":" → root OFS_ROOTBLK, `/`-separated subdirectories, final component file OR dir), allocates a `FileLock` {fl_Key=block, fl_Access=mode, fl_Task=handler port, private cursor flp_Bucket/flp_ChainBlk=0} and returns its BPTR. **UnLock** gets the port back through the lock's `fl_Task`, sends `ACTION_FREE_LOCK` (FreeMem). **Examine** sends `ACTION_EXAMINE_OBJECT` → `ofs_fill_fib` (DiskKey=block, DirEntryType=sec_type, FileName=BCPL name→C string, Size=byte_size@324 if file otherwise 0) + cursor reset. **ExNext** sends `ACTION_EXAMINE_NEXT` → `ofs_dir_next` (state machine: walks the current hash chain then advances bucket by bucket in the hashtable, fills the FIB of the entry, advances the cursor stored INSIDE the lock). Vectors 14/15/17/18 wired (DateStamp -192 stays vector 32 = canary). **Offset `OFSB_FILESIZE`=324 verified** on the test ADF (kickslop block 866 → 1024) BEFORE building, reconfirmed by the boot assertion. Proof **DOS LOCK EXAMINE OK** (`d3i_client`, pri 5, emits under ser_lock): (A) Lock("kickslop")→Examine → DirEntryType<0 (file) AND fib_Size==1024 (oracle read@324→write@124→readback); (B) Lock(":")[root]→Examine (DirEntryType>0, directory)→ExNext in a loop finds the 1024-byte file entry (= kickslop specifically). RED `OFS_NO_DIRNEXT` (ofs_dir_next returns found=0 straight away → ExNext never finds anything → marker absent, **D1 OFS READ stays GREEN** = isolates enumeration from the proven read path). **DELIBERATE clean-room deviation**: the real AmigaDOS keeps ExNext's cursor in the FIB (fib_DiskKey); we keep it in the lock (one lock = one enumeration; enough for the harness, documented in `dospkt.i`).
- **REAL OFS streaming DONE** (`src/dos/ofs.s`, `handler.s`, `ofs.i`): the DF0: handler NO LONGER buffers the whole file at FINDINPUT. New primitives `ofs_stream_open`/`ofs_stream_read`/`ofs_stream_seek`: one state per FileHandle (`SS_*`, a single AllocMem = fields + IOStdReq + 512-byte block buffer) holds a cursor {byte_size, pos, first_data, cur_block, blk_base}. `ofs_stream_read` loops incrementally — loads the current data block (512 bytes), advances via `next_data` when exhausted, copies `min(rest of block, rest requested, rest to EOF)` — O(1)=512-byte footprint per handle instead of O(file size). `ofs_stream_seek` = "dumb seek": rewind to the 1st data block if the target is backwards, otherwise `pos=cible`; forward movement is done lazily by `ofs_stream_read`'s advance loop. **No size cap any more** (the old `HND_FILEMAX`=`DOS_FILEMAX`=32 KB disappears from the handler; `DOS_FILEMAX` remains for LoadSeg's buffer `LS_LOADMAX`). `ofs_read_file` (D1) + `dos_loadseg` (D2) remain INTACT (direct call, outside the handler) → independent anchoring. Proof **OFS STREAM OK** (`d3j_client`, pri 5, under ser_lock): opens "BigData" (48000 bytes **> old 32 KB cap**, 99 OFS data blocks), reads it ENTIRELY in 4096-byte chunks (12 Reads, cursor maintained between calls) → total==48000 AND sentinel `$B16B00B5` in the last 4 bytes; then cross-block `Seek`(500, BEGINNING) + `Read`(4)==`$A5EE3780`. The old whole-file handler would have truncated at 32 KB → **self-sufficient** proof of the lifted cap (which the old code could physically not produce). RED `STREAM_CAP32K` (re-caps reading at 32 KB → BigData truncated → "OFS STREAM OK" absent; all files < 32 KB — kickslop/d3dtest/e3cmd/bigseg/startup — are still read ENTIRELY → D3B/D3C/D3D/E3/F1/D3E/LOADSEG BIG GREEN = isolates PRECISELY the raising of the cap). Test file added to the ADF (`tests/mk_bigdata.py`) without disturbing the layout (spanning blocks 10/11 checked intact).
- **Forbid atomicity at the preemption point DONE** (`src/exec/interrupts.s`) — PRE-EXISTING bug revealed by streaming. `ser_puts`/`ser_lock` relied on `Forbid` to serialise serial emissions, BUT the preemption path did not respect Forbid: `intr_isr_defer` (common int2/int3/int6 tail) consumed an `EB_ATTNRESCHED` set BEFORE the Forbid (stale quantum) or by `exec_Signal` of a higher-priority task DURING the Forbid, and switched at IRQ exit testing ONLY the S bit of the saved SR — NOT `EB_TDNEST`. Consequence: an emitting task under Forbid got preempted in the middle of `ser_puts` → markers interleaved char by char (invisible as long as the emissions were short/separated in time; streaming lengthened the emission windows → D3B/DOS-IOERR collision). **Fix**: `EB_TDNEST`/`EB_IDNEST` guard added in `intr_isr_defer` (if Forbid or Disable active → no deferred dispatch; AttnResched stays pending, consumed at the next non-forbidden IRQ exit or by Permit's voluntary yield via `trap #1`). Same guards as `sched_server` (which, for its part, already tested them before SETTING AttnResched). VOLUNTARY switches (Wait `trap #0` / yield-Permit `trap #1`) go directly to `intr_exit` without going through the guard → unchanged (correct). DETERMINISTIC proof **FORBID ATOMIC OK** (`task_fa` pri 3: Forbid → Signal(`task_fb` pri 7, arms AttnResched since 7>3) → waits 2 VBlanks UNDER Forbid ≥1 IRQ exit → `task_fb` did NOT run → emits). RED `SCHED_NO_FORBID_GATE` (removes the guard → fb preempts during the Forbid → flag set → marker absent; **M3F LIVE stays GREEN** = the scheduler is not broken, only the guard is missing). Timing proofs M7A/M7L/M3F non-reg. ⚠️ Corrects the earlier belief "ser_lock = total atomicity" (it was temporal separation, not mutual exclusion).
- **expansion.library (autoconfig, parity) DONE** (`src/exec/expansion.s` + `expansion.i`): AUTOINIT NT_LIBRARY resident module pri 110 (1st after exec). ExpansionBase = Library + `eb_Flags`(34) + list of ConfigDevs. Real functions at the real LVO offsets (confirmed on AROS `rom/expansion/expansion.conf`): `AddConfigDev`(-30, AddTail into the list), `AllocConfigDev`(-48, AllocMem CD_SIZEOF CLEAR), `FindConfigDev`(-72, walks the list, matches `er_Manufacturer` UWORD + `er_Product` UBYTE, -1 = wildcard), `FreeConfigDev`(-84); the rest (ConfigBoard/ReadExpansionRom/MakeDosNode/AddBootNode...) = `exp_null` (hardware probe/volume mounting deferred). Proof **EXPANSION OK** (synchronous, early): `OpenLibrary("expansion.library",37)` → 0 (KS 2.0 gate) + `(...,34)` → base; `AllocConfigDev`→sets manufacturer/product→`AddConfigDev`→`FindConfigDev` exact + product wildcard + absent ID = miss; cleanup guarded (Remove only if `ln_Succ`≠0). RED `EXP_NO_ENQUEUE` (AddConfigDev adds nothing → FindConfigDev fails → EXPANSION OK absent, no crash). **Lemmings NOTE**: the bootblock opens `expansion.library` at **v37** (KS 2.0) → our V34 gate returns 0 → the bootblock skips its expansion branch (it tolerates it). This module is **honest parity**, it does NOT unblock Lemmings. 15/16 resident ROMTags (RESMAX).
- **input.device (#2) DONE** (`src/exec/input.s`): AUTOINIT resident device NT_DEVICE pri 40, `BeginIO` by io_Command. **Handler chain** of InputEvents sorted by pri (struct List, Enqueue): `IND_ADDHANDLER`/`IND_REMHANDLER` insert/remove an Interrupt struct; `IND_WRITEEVENT` walks the chain (handler: a0=event list, a1=is_Data, a5=is_Code → d0=list for the next one — server idiom, robust to a chain change via the saved Succ). `IND_WRITEEVENT` = PUBLIC injection point (Intuition uses it) → proof in isolation = the real mechanism. Marker **INPUT OK** (FindName input.device + 2 handlers pri 10/0 + WRITEEVENT of a RAWKEY $34 → call order h1<h2 + keycode relayed); RED `INPUT_NO_PROPAGATE` (chain not walked → INPUT OK absent, device+ADDHANDLER intact). Deliberate #2 deviation: no input.task nor opening of keyboard/gameport (chain executed in the context of WRITEEVENT's caller); the LIVE keyboard → input.device → console wiring will be done in #3 (real console.device = natural consumer of IND_ADDHANDLER).
  **M7k postponed** (decision 2026-10-15): the INTREQR decoding of levels INT1/INT4/INT5 has no real consumer
  today (audio=M4+, disk=M6, serial later) -> folded into the relevant subsystem when it
  arrives, with a real consumer and a real test (not a throwaway synthetic self-test).
- **Custom-chip parity with 1.3 (2026-11-02)** (`docs/analysis/custom-chips-v34.md` §7): `AddIntServer` enables the
  chain's INTENA source and `RemIntServer` disables it when the chain empties (`src/exec/interrupts.s`,
  `execmisc.s`; dev marker `INTSRV INTENA OK`); `LoadView(NULL)` leaves the DMA on, sends the copinit to an empty
  list and resets the display registers by CPU, and the VBlank server reloads COP2LC even without a View
  (`src/graphics/graphics_lib.s`); disk.resource enables DSKEN once, trackdisk only arms DSKLEN and leaves the
  audio ADKCON bits alone (`src/exec/diskres.s`, `trackdisk.s`); graphics init detects PAL/NTSC from the beam and
  fills the standard-dependent GfxBase fields and ExecBase VBlankFrequency (`gfx_detect_std`). Since 2026-11-13 an NTSC
  verdict needs two wraps whose previous sample was past line 240 (an interrupted loop no longer reads a PAL frame
  as NTSC, REMAINING-WORK A15).
  **Long frame forced (2026-11-08)**: graphics init and `LoadView(NULL)` call `gfx_longframe` (VPOSW := VPOSR |
  `$8000`, written outside lines `$xFF`, graphics-display-v34 §7.2). Amiberry and WinUAE start with LOF = 0 and a
  non-interlaced Agnus never toggles it, so every PAL frame ended at line 311; Andromeda "D.O.S." waits for line 312
  and hung there (vAmiga starts with LOF = 1). VPOSR reads `$8000` after boot; the demo runs on dev and prod ROMs.
  **CIA servers take their resource from IS_DATA (2026-11-08)**: `cia_server` (`src/exec/cia.s`) replaces
  `ciaa_server`/`ciab_server`, which read the resource base from the low-RAM globals `$52C`/`$530` (removed). The
  PORTS server gets it in its RAM Interrupt, the EXTER vector in `IntVects[EXTER].iv_Data` after `SetIntVector`
  (the ROM Interrupt cannot hold it), timer.device keeps its own copy (`TIMER_CIAA`) for the lost-interrupt
  recovery. Andromeda "D.O.S." overwrites low chip RAM; with the dev ROM's CIA-B timer still running, the next INT6
  jumped through the overwritten pointer (SOFTWARE FAILURE, address error).
  **Workbench drop, Disk menu, ghosting (2026-11-09)**: `wb_drop` resolves a released icon against the window under
  the pointer (layers.library WhichLayer, base in `WBS_LAYBASE`) and the icon under it (`wb_hit`); moves by Rename on
  the same volume (`wb_samevol`: fl_Volume of two locks), copies with `wb_cptree` otherwise, then writes the .info with
  the new position. `wb_menustate` keeps the 13 menu items in step with the selection (`WBS_MENUMASK`, OnMenu/OffMenu
  of the shared strip on the backdrop window). `wb_emptytrash`, `wb_initialize` for the Disk menu.
  **Workbench selection flags, IntuiMessage qualifier (2026-11-09)**: one byte per icon (`VE_SEL`, `DR_SEL`) holds the
  Workbench selection; `wb_drop` works on the whole selection for a Shift drag. `IB_QUAL` (IntuitionBase, private)
  holds the qualifier of the input event being handled, filled from the ring (buttons) or the key; every IntuiMessage
  carries it. gameport's VBlank server puts `KBD_QUAL` in the system mouse's RAWMOUSE events.
  **Workbench left-out icons, DiskCopy drop, Discard of several (2026-11-09)**: icons left out on the backdrop live in
  `LO_*` records (DiskObject, position, selection byte, name, path; up to `WB_MAXLEFT`), numbered after the volumes
  (`WB_LEFT0`) in the backdrop window, so `wb_hit`, `wb_iconrect`, `wb_drawwin` and `wb_openicon` treat them as icons
  of window 0; they are kept in memory only, and `wb_loadicons` skips the objects that are left out. `wb_drop` mode 2
  leaves an icon out, and a drop back into a window brings it home (`.ob_unleft`). A disk dropped on another disk
  launches SYS:System/DiskCopy through `wb_launch2` (two project WBArgs: FROM, TO). A project or disk launch builds argument 0 with
  `wb_toolarg` (default tool as written; DupLock of the icon's directory, or 0 for a name with a volume), gives the
  process the project's directory as `pr_CurrentDir` and the opened icon's `do_StackSize` (4096 at least). `wb_discard` runs `dc_one`
  (requester + `wb_rmtree`) for each selected icon, then deselects and re-reads the window once.
  **Workbench free slots, busy pointer, selection across windows (2026-11-09)**: the selection flags may be set in
  several windows; `wb_selnext` iterates them (desktop, then drawers), `wb_selclr`/`wb_selfix` repair the counters
  when a drawer closes or is re-read. `wb_drop` walks the whole selection, records the source windows that lost an
  object in `DP_MOVED` (one bit each) and re-reads them; mode 3 (`.ob_slot`) picks a free grid cell of the target
  directory's open window. `wb_busy` sets the hourglass (CHIP copy in `WBS_BUSYD`) on every Workbench window and
  clears it afterwards. Since 2026-11-13 `wb_openall` (double-click, Workbench/Open) runs under it as well, as 1.3
  does (spec workbench-task-v34 §11): a drawer keeps it until its last icon is drawn, a tool until CreateProc and
  PutMsg are done; `wb_opendrawer` gives a window opened while `WBS_BUSYON` is set the busy pointer too (§3.2).
  **Workbench device icons (2026-11-09)**: the desktop records (`VE_*`) also hold device icons (`VE_DEV`, `VE_NODE` =
  device node, `VE_DATE` = DiskType). `wb_vscan` collects the filesystem devices under Forbid (`wb_isfsdev`), then
  asks each its DiskType with its own packet (`wb_diskinfo`), adds a `wb_vdev` record for a non-DOS, inhibited or
  unreadable disk, and drops it when the type changes.
  **trackdisk DMA buffer kept (2026-11-09)**: `td_dmabuf` allocates the chip buffer of the disk DMA once
  (`TD_DMABUF` at $754, `TD_DMASIZE` = an encoded track, 13,630 bytes, which also holds a raw read) in
  `trackdisk_initfunc`, and every raw read (`td_read_track`) and track write (`td_flush_slot`) uses it; nothing frees
  it. Accesses are serialised by the device semaphore, so one buffer serves every drive.
  **Ejection with unwritten tracks (2026-11-09)**: on a disk change trackdisk drops the unit's clean tracks only
  (`td_cache_forget`); a modified track stays until written (the drive has a floppy again) or dropped by CMD_CLEAR
  (`td_cache_drop`); `td_flush_slot` answers TDERR_DiskChanged for an empty drive and `td_pinned` keeps such slots
  out of the LRU choice. The DOS handler (`hnd_unwritten`) puts up "You MUST replace volume" when the volume it
  detaches still has a write-back to do, and sends CMD_CLEAR on detaching and before mounting. exec's `reschedule`
  preserves every register (Permit/Enable must).
  **File stream reuses its buffered block (2026-11-09)**: `ofs_stream_read` keeps the number of the data block in
  the handle's buffer (`SS_BUFBLK`, `ofs.i`) and fetches it from trackdisk only when the cursor moves to another
  block; a seek through the block tables clears it. Workbench 1.3.3 boot 71 s -> 61.7 s (1.3: 69 s).
  **Stack margins (2026-11-09, 2026-11-10)**: processes and handlers created by the BCPL runtime get `CP_STKEXTRA` =
  1024 bytes over their BCPL stack (measured use of our 68000 runtime: 868 at most, 668 in a long Shell session with a
  requester; the BCPL part keeps more than 1,500 bytes untouched); a command's stack gets `RC_STKEXTRA` = 2048
  (with 4096, at least 5,088 bytes of every command stack stayed untouched over 38 commands), in `runcommand` and,
  since 2026-11-12, in the ROM shell (`shell.s`), which ran its commands on `cli_DefaultStack` alone: `delete ... all`
  over eight nested directories takes 4,440 bytes of BCPL frames plus 876 for our runtime and overflowed 4,000
  (it hung from 5 levels; the real 1.3 survives 5 and fails from 6, dos-cli §7; now 8 pass). The
  RAM handler keeps its 2,220 bytes (545 used at most under a deep RAM: workload).
  **FileHandles without a name buffer (2026-11-09)**: `dos_fn_open` builds the BSTR of the name on the caller's stack
  for the open packet only; a FileHandle of this dos is 44 bytes + its private fields (`FH_WBUF`, `FH_WCNT`,
  `FH_OWNER` = `DOS_FH_MAGIC`), 60 bytes with the getvec header instead of 316. `dos_ownfh` recognises them by size and
  mark before touching the private fields (a FileHandle built by a program has neither).
  **Menu selection (2026-11-09)**: `mn_pick` (`src/intuition/menus.s`) is intuition-input-menus §3.8: the menu
  session's NextSelect chain has its head in `IB_PICK` (MENUPICK carries it), MENUTOGGLED stops a second toggle until
  the next click, MutualExclude unchecks the named CHECKIT siblings and a changed check mark redraws the box
  (`mn_repaint`, sizes in `IB_BOXW/H`, `IB_SUBW/H`). The left button during a menu (`mn_lbutton`, `IB_MNDRAG`) selects
  each code passed over. `mn_hlrect` draws HIGHCOMP, HIGHBOX (complemented frame, clipped by the box) and HIGHIMAGE
  (SelectFill / ItemFill) and keeps HIGHITEM. The working flags of the bar are reset when a menu opens and before a
  keyboard shortcut (`mn_clrflags`).
  **exec: Signal and AddTask reschedule (2026-11-09)**: a task they put at the head of TaskReady gets `Reschedule`
  (exec-scheduling-v34 §2.7): from a task outside Forbid/Disable it runs at once when its priority is >= the caller's
  (Schedule's >= rule); from an interrupt or under Forbid only SAR is left. AddTask returns the head of TaskReady.
  InitResident adds an AUTOINIT base through AddLibrary / AddDevice / AddResource (LIBF_SUMUSED bases are summed:
  mathffp initialises its flags to SUMUSED|CHANGED, $04 at rest as on 1.3). WaitIO leaves the reply port's signal
  bit in D1.
  **Strap in the initial task (2026-11-09)**: the boot context no longer runs the bootblock. It installs the pointer
  handler (`ptr_wire`, intuition's mouse input from then on) and creates the initial task `strap_task`
  (`src/exec/boot.s`, a process named "exec.library", 4 KB stack, coldstart-hardware-v34 §4.4), then starts the
  scheduler. The task, in user mode with interrupts on as on 1.3: DF0: attempt (`strap_boot`), else RomBoot (a
  BootPoint that starts dos ends the task in `boot_dos_start`), a second DF0: attempt (uae-hd-boot-v34 §3 item 4),
  else the insert-disk screen and the watch loop: every 0.5 s a floppy inserted into the drive seen empty gets a new
  attempt, without RomBoot. Booted: `dw_teardown` removes the requester handler and `gfx_display_free`
  (`src/graphics/gfx.s`) the boot screen when they exist (LoadView(NULL), copper lists, planes, structures, through
  `BOOT_SCREEN` at `$7DC`); the dos init entry gets the DF0: BootNode, then `boot_dos_start` (mount list under
  Forbid, Initial CLI, RemTask); another entry point is jumped to from the task. A bootblock returning D0 ≠ 0 gets
  the recoverable Alert $30000001, then the insert-disk screen (§3 item 2). Same free memory on the Workbench after
  a floppy inserted on the kitten screen as after a power-on boot. A bootblock that waits on intuition
  (`tests/imenu_probe.s`) now works at power-on.
  **Drives and file system (2026-11-09)**: DF1:-DF3: mounted (`mount_dfn` above). ExNext keeps no state (rom-
  filesystem-v34 §4): `ofs_dir_next` takes the next entry from the FIB, the hash-chain successor of `fib_DiskKey`,
  then the slots after the hash of `fib_FileName` (a BSTR on the packet side: `dos_fn_exnext` converts the caller's
  C string back with `dos_c2bstr_ip`, and back to C on failure); the lock no longer carries a cursor (FileLock = 20
  bytes). At an ejection with locks or open files, `hnd_parklocks` moves the volume's locks to `dl_LockList`;
  `hnd_findvol` re-adopts them when a drive sees the disk again (`fl_Task` := its port); FREE_LOCK looks there for a
  lock missing from the handler's list and removes an absent volume's node with its last lock
  (rom-filesystem-v34 §3.4, disk-change-v34 §2.2).
  **console.device input rings and RastPort state (2026-11-09)**: each ConUnit carries a 255-byte input ring
  (`CU_RING`, `CRG_*` in `exec.i`), the base one more for the readers without a window (keys typed while no window is
  active). `console_input_handler` (`src/exec/console.s`) hands each event to `cih_unit` for the active unit, for every
  unit when the qualifier carries MULTIBROADCAST, or to the window-less ring when no window is active; raw reports
  and cooked keys (converted into a 127-byte buffer, all or nothing) go into that unit's ring, then
  `con_servereads` serves every waiting CMD_READ whose ring has bytes, in queue order. CMD_READ with io_Length 0
  replies −4, −1 reads one byte, CMD_CLEAR empties the unit's ring. `cu_rpwrite` wraps each window write as
  console-keymap-v34 §2.2: the window RastPort's Mask..AreaPtSz, AreaPtrn, minterms, Font, AlgoStyle..TxSpacing and
  pen position are saved, the unit's copy (cu_Mask … cu_TxSpacing, taken from the window at open) installed, the
  write done, the result copied back into the unit (not cu_FgPen/cu_BgPen, which hold the SGR pens) and the
  RastPort restored. Probe: `tests/concmd_probe.sh` (ZERO, RING, RP lines).
  **POINTERPOS events (2026-11-09)**: `pointer_input_handler` (`src/intuition/pointer.s`) turns IECLASS_POINTERPOS
  without RELATIVEMOUSE into a relative RAWMOUSE ((position − ib_MouseX/Y) × PointerTicks, RELATIVEMOUSE set,
  intuition-prefs-v34 §6), so a program moving the pointer with input.device IND_WRITEEVENT drives intuition.
  **Intuition input against the 1.3 probe (2026-11-09)**: the input task's ring slots (`IB_EVSZ` 18) carry each
  event's ie_TimeStamp, which becomes `IB_SECONDS/MICROS` while it is handled (movements: `IB_MVTIME`); IntuiMessages,
  CurrentTime and the DMRequest double click use it (intuition-input-menus §1.3 point 4), and gameport stamps its
  mouse events with the system time (`timer_now`), as the keyboard feeder does. Amiga + arrows / Alt drive the
  pointer and the buttons (`ptr_keymouse`, §1.7). A left click on the screen background deactivates the active
  window; the right button opens the (empty) bar for a window without menus; MENUPICK chosen with the mouse
  carries IAddress 0; an item whose check mark changes loses HIGHITEM. `tests/imenu_probe.s` (§5) now gives the
  1.3 NextSelect chains (2056, 0052/0056, 415B, 405B, 4153).
  **Pointer in high-resolution units (2026-11-09)**: PTR_X/PTR_Y hold ib_MouseX/Y themselves, hires pixels and
  interlaced lines (intuition-input-menus §1.4; bounds `PTR_XMAX` 640 and twice `PTR_YLIM`); `ptr_ticks` divides the
  counts by PointerTicks (the 1.3 shift-and-carry rule for 1, 2, 4), the sprite goes to PTR / 2, `it_scrpos` halves
  x unless the screen is HIRES and y unless it is LACE, IB_YMIN and the screen drag count interlaced lines (a
  non-LACE screen moves by whole lines, the odd one kept). The insert-disk requester halves the absolute position.
  The boot pointer proofs run without intuition (INT_IBASE set aside, so no PointerTicks scaling) and give the
  pointer back: "M6R LIVE OK" passes again and the pointer starts at (0, 0) instead of the proof's leftover. The
  probe now gets the 1.3 positions (step 2: 0021 / FE7D / 0047 / FEA3; step A: six MOUSEMOVEs 0064..0069; step D:
  +50, +53, +56, then −1 in Y).
  **String gadget display (2026-11-09)**: `str_text_nc` (`src/intuition/gadgets.s`) follows intuition-strgad
  §4.3-4.4. STRINGCENTER/STRINGRIGHT with NumChars < DispCount set DispPos to minus the pad; the left pad is drawn
  from a constant row of spaces, at most MaxChars − 1 − NumChars cells (halved for CENTER); the right part is cleared
  by writing spaces into Buffer from NumChars to the end of the box, drawing them, then putting the NUL back, so the
  bytes past the NUL stay spaces as on 1.3. Cursor: GADGHNONE none, GADGHIMAGE the SelectRender (else GadgetRender)
  image or border, otherwise the cell complemented through `gad_comp` (GADGHBOX: its outline). `tests/strg_probe.sh`
  prints DispCount/DispPos/Buffer for a centred and a right-aligned gadget and saves the GADGHBOX cursor (box.png).
  **IDCMP ports and REFRESHWINDOW (2026-11-09)**: `wn_mkport` names the port "IDCMP" and AddPorts it,
  `wn_freeport` RemPorts it when it is linked (intuition-input-menus §2.2, intuition-windows §3). REFRESHWINDOW
  goes through the window's message pool (`wn_refreshmsg` → `wn_sendmsg`: event time, qualifier, Window.MouseX/Y)
  instead of one embedded message, so each repair sends one while LAYERREFRESH stays set (§2.4; `WDX_IMSG` removed,
  the window is one IntuiMessage smaller). Workbench (`src/dos/workbench.s`): drawers open with IDCMP 0, take the
  desktop window's UserPort and ModifyIDCMP their classes (workbench-task §9: no port of their own); `wb_getmsg`
  takes the window's first message out of the shared port, and `wb_detach`, before CloseWindow, replies the
  window's messages still queued (they live in the window), clears UserPort and calls ModifyIDCMP(0)
  (workbench-task §4.1). A drawer costs 40 bytes less.
  **Deferred ActivateGadget and activation messages (2026-11-09)**: ActivateGadget only records the gadget and its
  window (`IB_STRPEND` / `IB_STRPWIN`, a second call meanwhile returns 0); the input task, before the next ring item,
  activates it if its window is still the active one and nothing else is going on (`str_pending`), then hands that
  item to the editor; `it_keyin` already routes a key to the ring while a gadget is pending, so the key that
  triggers the activation edits the gadget (intuition-strgad §1.2). `gad_forget` drops a pending gadget with its
  window or the gadget. `it_setactive` gives INACTIVEWINDOW / ACTIVEWINDOW the screen's pointer position relative to
  each window; when a program causes the activation (OpenWindow, ActivateWindow, CloseWindow: FindTask differs from
  `IB_INTASK`) both messages carry qualifier 0 and the time of the last event handled when the call was made (taken
  under Forbid after sending, so the receiver never sees another value), OpenWindow's taken at its entry
  (`IB_OWTIME`), as 1.3's deferred queue does (intuition-input-menus §1.10, probed with `CT` lines).
  **Menu and verification messages, Preferences rows (2026-11-10)**: verifications (`it_verify`) and the MENUUP that
  closes a menu (`mn_menuup`) send IAddress 0, the event's raw value (input-menus §2.3, §2.5). A menu shortcut ring
  item keeps the previous event's time during `mn_keypick` (handled before the time update, §1.3 point 3), its
  messages carry the key's qualifier and MENUPICK the pointer relative to the window. A movement keeps its own
  qualifier (`IB_MVQUAL`), so a keyboard-mouse MOUSEMOVE carries its key's. SetMenuStrip computes each menu's
  JazzX/JazzY/BeatX/BeatY (§3.2, §3.5: union of item rectangles and ItemFill/SelectFill extents, the active
  screen's menu borders); the menu box itself is still laid out by `mn_openbox`. `pf_apply` adds RowSizeChange to
  NormalDisplayRows once (`IB_RCDONE`, unless wb_Height is set) and moves the pointer's Y bound
  (intuition-prefs §3.3); the Workbench screen takes NormalDisplayColumns as its width and the pointer its X bound,
  and ColumnSizeChange is applied the same way since the generic MakeVPort window (below).
  **Generic MakeVPort window and colours (2026-11-10)**: REMAINING-WORK C4. The three fixed windows (lores 320,
  hires 640, overscan 352×272) give way to `mv_horz` (graphics-display §4.4 points 1-10): from DWidth, vp.DxOffset,
  View.DxOffset and RxOffset (halved in HIRES) it computes the fine scroll, right clipping at MaxDisplayColumn (10
  earlier with a scroll), the plane offset, DDFSTRT (one word earlier for a scroll), left clipping at
  MinDisplayColumn / 2, DDFSTOP (capped at $D8, $D4 in HIRES), the bytes fetched, hence the modulos, and DIWSTRT /
  DIWSTOP. Dual playfield: each playfield computed alone, the earlier DDFSTRT and later DDFSTOP kept, the playfield
  that starts later fetches one word earlier, DIWSTOP one less when the scrolls differ. Colours (§4.2-4.3): ncol =
  16 with HAM or DUALPF, otherwise 1 << min(depth, 5); with SPRITES and fewer than 5 planes also COLOR16..Count-1;
  a NULL ColorMap takes the default table. Intuition forces SPRITES in a screen's ViewPort (intuition-screens §2),
  so the pointer colours 17-19 still load. The insert-disk overscan screen is now a ViewPort moved by
  `GFX_BOOT_DX`/`GFX_BOOT_DY` (−16, −8) instead of a special window. `tests/mvport_probe.sh` checks the 13 probed
  rows of §4.4 (window, fetch, scroll, modulos, plane pointers, top BPLCON0, colour count, lead-in line): all equal;
  the previous ROM differed on nine of them (HIRES DDFSTOP $D4, DW=400, Dx=20/DW=200, colour counts).
  **Insert-disk screen: KSS logo and build number (2026-11-10)**: the kitten photo gives way to the user's pixel-art
  logo (`assets/boot_screen/kss_logo.svg`, 200 × 200), rasterized by `mk_bootscreen.py` at (16, 36) on a Workbench
  purple background; the packed planes take 14,686 bytes instead of 39,073 (production ROM 24.7 KB smaller).
  `gfx_display_init` calls `gfx_boottext` before MakeVPort: a RastPort on the stack over the boot BitMap, topaz 8,
  pen 1 (black), JAM1, "Insert disk" / "in DF0:", an empty line, "KickSlopStart" and the version from the ROM ID
  field (`kss_idstr` in `boot.s`, written by `mkrom.py --id`, also present in the soft-kick image), cut into lines
  of 15 characters (the column right of the logo). README image `assets/boot_screen/insert_disk.png` is an Amiberry
  capture; its logo area equals the generated reference pixel for pixel. The dev ROM's D3 test clients (d3c-d3j
  but d3g, which reads no file) are created only when `td_disk_present` finds a floppy, so the dev ROM booted
  without a disk reaches this screen too instead of stopping on the "No disk present" requester. On NTSC
  (`DISPF_NTSC`) the ViewPort shows the middle 216 of the 272 lines (`GFX_BOOT_NTSC_H`, RyOffset 28): the logo stays
  whole with 8 spare lines above and below it, where the full height ran past MaxDisplayRow and lost its bottom.
  **MrgCop merges by line (2026-11-10)**: REMAINING-WORK C4, graphics-display §5.2. `gfx_MrgCop` keeps one record
  per stream on its stack (fragment, VSprite stream, UCopList, added in chain order) and repeats: emit every
  stream's MOVEs up to its next WAIT, then the WAIT with the smallest key (vp.DyOffset + v [/2 LACE]) × 1024 + h,
  examining the records from the last one (bottom ViewPort first, UCopList before VSprites before the fragment) so
  ties go to the stream added last. The 3-entry pseudo-WAITs now give one WAIT, none when it repeats the previous
  WAIT (no padding NOPs: the MOVEs after a WAIT run two copper slots earlier, as on 1.3); line 255 is crossed with
  WAIT (255, $DE), or (255, last DDFSTRT) after a HIRES 4-plane BPLCON0 with DDFSTOP $D4. The UCopList is no longer
  copied into the fragment by MakeVPort: MrgCop reads `vp_UCopIns` (its CopLists in chain order, CEND = end), so a
  user WAIT below its ViewPort lands where its line says and a UCopList set after MakeVPort is taken at the next
  MrgCop (§6). CMove/CWait make a 16-instruction CopList when there is none, CBump goes on to a following block of
  16 when one is full, UCopperListInit reuses FirstCopList and empties its chain. A fragment's header now points at
  its first MOVEs in the master (the lead-in WAIT has no fixed size any more): ScrollVPort, SetRGB4 and the
  short-frame plane patch address them from there. Contiguous ViewPorts (§5.4) give `9001 0100 1200 0100 0200` as
  on 1.3. Fragments lose the 64 reserved UCopList entries (768 bytes of chip RAM less per ViewPort).
  `tests/mrgcop_probe.sh` checks nine cases against §5.2-5.4 and §7.3 (lists of §5.3, line 255 at $DE and at
  DDFSTRT, UCopList inside and below its ViewPort, stacked and contiguous ViewPorts, interlace, SetRGB4 and
  ScrollVPort on the shown list): all equal; the previous ROM failed five of them.
  **S-sized leftovers (2026-11-10)**: REMAINING-WORK C5, C10-C13.
  - exec (C5): timer.device owns the quantum as on 1.3 (timer-v34 §2-3, exec-scheduling §2.3): its init sets
    ExecBase Quantum = Elapsed = 16, its VERTB server decrements Elapsed and at 0 reloads it and sets TQE without
    asking for a reschedule, and every dispatch reloads Elapsed. The production ROM no longer has a round-robin
    server: the quantum never preempts. The dev ROM keeps `sched_server` (pri 20) because its demo tasks spin at
    priority 0 without waiting. Software interrupts run at SR $2000 with SOFTINT off in INTENA meanwhile
    (`softint_server`, which also keeps d2-d7/a2-a4 for the dispatcher); the level-1/4/5 dispatcher tests each
    source again just before its call, since a nested level-1 interrupt may have served it. Signal returns the
    previous tc_SigRecvd in D0. `tests/sched_probe.sh`: Quantum $10, Elapsed counting down, Signal's D0, SR $2000
    and INTENA bit 2 clear inside a software interrupt (the previous ROM failed all three).
  - Paula autovectors (C12, custom-chips §3.3): every level 1-6 handler returns at once (RTE, nothing
    acknowledged) when INTEN is clear (`INT_ENTRY`); sources are served in the 1.3 order (level 3 BLIT, VERTB, COPER;
    level 4 AUD1, AUD3, AUD0, AUD2; level 5 DSKSYNC, RBF) from per-level tables; a server chain header is 22 bytes
    (List, CLR mask, SET mask, acknowledge word 0 for NMI, spare).
  - Coldstart (C11, coldstart-hardware §5.1, §6): the LED bit toggles after ColdCapture when the old ExecBase
    passed the first checks; the cold path zeroes chip RAM from $108 (the low-RAM variables excepted) and the slow
    RAM (`CLRMEM`, 4 movem of 8 registers per round, no stack); $100/$104 stay for alert_boothook. The boot
    self-test is skipped when KickMemPtr survived a warm reset, so that it does not write over KickMem areas before
    `kick_reserve` reserves them.
  - graphics (C10): GfxBase BlitLock counts the OwnBlitter requesters - 1 (−1 free, BlitNest −1). CloseFont replies
    a removed font only when its accessors reach exactly 0 (graphics-text §10.5). ClipBlit within one RastPort
    whose rectangles touch re-sorts the layer's ClipRect list (`cb_sort`, graphics-blitter §5.3 step 3), and
    BltBitMapRastPort sends a piece whose source and destination are the same BitMap through BltBitMap (row buffer,
    bottom-up when needed): its forward byte walk smeared a copy to the right. `tests/clipblit_probe.sh`: an
    obscured SMART_REFRESH window copied onto itself 8 pixels right, 0 wrong pixels (previous ROM 7,080, without the
    sort 480).
  - trackdisk (C13): TD_FORMAT checks for a floppy like CMD_WRITE before anything is cached: 29 at once, where it
    used to cache the track as modified and fail at the write, leaving a dirty track behind
    (`tests/tdcode_probe.sh`, FORMAT-NODISK).
  **Seek: only the step pulses are masked (2026-11-10)**: `td_seek` held Disable for the whole head move (3 ms per
  step plus 18 ms of settling, more than a frame for a single cylinder). Caesar's title rewrites its bitplane
  pointers from its own level-3 handler (hooked on the autovector) while the game loads; a seek delayed that
  VBlank past the start of the picture, and the frame was fetched from stale pointers (garbled, shifted or
  one-plane pictures, about one capture in three). Disable now covers each step pulse (~0.3 ms, the CIA-B PRB
  writes that the INT6 race of 20b1e2f needs atomic) and the side selection only. Found with a GFXTRACE build
  (`-DGFXTRACE=1`: GTRACE counters at $7E0-$7FF on LoadView, MrgCop, MakeVPort and it_remake, all still after the
  language choice) and Amiberry watches on the custom registers (BPLxPT written by the game's handler every
  frame, copper idle). The real 1.3 shows the title clean apart from a one-second palette ramp
  (docs/analysis/caesar-boot.md §4); ours now does the same.
  **File system and graphics leftovers (2026-11-10)**: REMAINING-WORK C7, C10.
  - Large files (`ofs.s`, `ofswrite.s`): `ofs_div488` divides a 32-bit byte count or position by 488 in two `divu`
    steps (32-bit quotient, remainder in d1) and `ofs_mul488` multiplies by shifts; fib_NumBlocks, Seek, Read and
    Write use them, and the 65,535-block guard of an old file opened for writing is gone.
  - Bitmap moves (`ow_bmmove`, start of `ow_writeback`): each modified bitmap block among the root's 25 gets a newly
    allocated block before it is written, the old one is freed and the root entry updated, repeated until no
    allocation moved another bitmap block (`BME_MOVED`, cleared by `ow_bmwrite`); OW_ERR is kept across it.
  - Moved disks (`dos_pktretry`, `src/dos/dos_lib.s`): a 218 refusal of READ/WRITE/SEEK (Res1 −1) now reaches the
    requester, which names the refusing handler's unit ("in unit  n", from ACTION_CURRENT_VOLUME) and comes back
    after each Retry or disk insertion until the volume is mounted by **that** handler (its port in `dl_Task`);
    a lock keeps "in any drive" and no requester once the volume is mounted anywhere (disk-change §2.4, §2.4.1).
  - QBSBlit (`gfx_QBSBlit`, `graphics_lib.s`): while the VBlank server runs it busy-waits until VBeamPos (0 up to
    MaxDisplayRow + 1) reaches `bn_BeamSync`, then queues like QBlit. Text (`draw.s`) uses `rp_TmpRas` as its line
    buffer when its size is at least the line's, clearing it word by word, and frees only a buffer it allocated.
  - gameport VERTB server (`src/exec/gameport.s`): `gp_poll` returns at once when JOY0DAT and the three buttons are
    unchanged, and a still relative mouse with nothing accumulated and its timeout not reached skips the unit
    work. `tests/waittof_probe.sh`: end of the VERTB chain line 14 (was 19), WaitTOF's earliest return line 16 (18;
    1.3: 12).
  - Clipped lines (`ln_draw`, `draw.s`): a piece of a clipped line jumps to the first point whose major
    coordinate enters its ClipRect: after k major steps the minor axis moved j = (2m.k + M) / 2M times and the
    error term is e0 + 2m.k − 2M.j, which stays in [2m − 2M, 2m) as in the step-by-step walk; the step into that
    point was minor when e < 4m − 2M (ONE_DOT), and the start pixel's COMPLEMENT pre-inversion is skipped since
    it lies before the ClipRect. Lines with M ≥ $4000 keep the walk. `tests/lineclip_probe.sh`: same plane
    fingerprints as the previous ROM, 1,348 ticks against 1,767.
  **Block sizes as on 1.3 (2026-11-10)**: `hnd_open` (`src/dos/handler.s`) no longer refuses a partition whose
  DosEnvec says de_SizeBlock ≠ 128 or de_SectorPerBlock ≠ 1. 1.3 always transfers 512 bytes at key × 512
  (rom-filesystem §8.7): de_SectorPerBlock is ignored, a device with larger sectors refuses the read of block 0, so
  the disk type is "BAD" ("Unreadable Disk" in Info, "Not a DOS disk / in unit  n" on access) as on 1.3, where the
  old refusal left the device closed and the partition looked empty ("No disk present"). de_SizeBlock ≠ 128 on a
  512-byte device sets the byte `HC_BADBS`, and `hnd_mount` then never accepts the root (type "NDOS").
  **CIA interrupt state at start (2026-11-10)**: `cia_init` (`src/exec/cia.s`) writes $7F to both ICRs, reads them
  (which clears their flags) and clears INTREQ PORTS/EXTER before creating ciaa/ciab: the soft-kick image starts
  without a reset on whatever the Kickstart in ROM left (softkick-real-ks13.md: CIA-B index pulse and TOD alarm
  enabled, flags pending).
  **S-sized leftovers and the last specified LVOs (2026-11-10)**: REMAINING-WORK C13, C14, D4-D7, A10.
  - exec (`tasks.s`, `execmisc.s`, `lists.s`, `libinit.s`, `interrupts.s`): ExecBase TaskSigAlloc ($0000FFFF) and
    TaskTrapAlloc ($8000), set by `init_traps`, are copied by AddTask, which also clears tc_TrapAble; AllocSignal
    takes a low byte of $FF as "any" and searches from bit 31 down; AllocTrap works in a 32-bit register whose upper
    half is the caller's d1; GetCC keeps d0's upper word; SetSR leaves the old SR in a0; Insert after a pred whose
    Succ is NULL inserts before it (the tail sentinel); FindTask, under Disable, ends with the running task's own
    name; MakeFunctions takes word offsets when funcDispBase is non-zero, and MakeLibrary passes the array after the
    -1 marker with the marker as base; InitStruct clears (size & $FFFF) / 2 words, does not realign after a byte
    repeat, and raises $81000007 for size code 11. The coldstart self-test expects AllocSignal(-1) = 31, then 30.
  - graphics: InitBitMap writes BytesPerRow, Rows and Depth only (d1 = BytesPerRow); AllocRaster is CHIP|PUBLIC;
    graphicsPrivate1/2 (`graphics_private`) return a6.
  - intuition (`screens.s`): BeginRefresh takes the screen's LockLayerInfo around BeginUpdate, sets WINDOWREFRESH
    (now in `intuition.i`) and locks the border layer of a GZZ window; EndRefresh tests `complete` as a word, unlocks
    the border layer, clears WINDOWREFRESH and, when complete, the window layer's LAYERREFRESH; AllocRemember's node
    has requirements 0, FreeRemember tests `reallyForget` as a word; `it_setmouse` sets GZZMouseX/Y = MouseX/Y −
    borders for every window.
  - dos: `dos_pktretry` returns 0 / −1 / a port; after a lock's 218 the packet is resent to the handler that now
    has the volume (`process.s`, `bcpl.s` resend to it). `bcpl_starthandler` puts a GV made by makeglobvec into the
    handler process's tc_MemEntry (`.sh_gvown`), so RemTask frees it. Every dos LVO but Exit, Execute and DateStamp
    goes through a relay `rl_<routine>` (macro `DOS_RL`, after `dos_vectors`) that returns D1 = D0 and A0 = 0.
    `ofs_stream_read` checks each newly read data block's checksum and returns −1 on a bad one, which the handler
    answers with Res2 `DOS_ERR_RW` (296); `dos_errreq` shows "Volume / <name> / has a read/write error" for 296
    after READ/WRITE; the data block's type is no longer checked. The validator's "met twice" text is "already set".
  - trackdisk: TD_MOTOR returns $FF / 0 and switches the motor on at once (td_getunit, td_motor_on); the decoder
    keeps the first defect met, gives 27 when the first sector found has a bad header and 22 when a good sector is
    not followed by a preamble and syncs at the 1088-byte pitch where no gap starts (codes in `disk.i`).
  - strap / soft-kick: the soft-kick bootblock returns `KSS_RESIDENT` ("KSSK") when the image already runs, and the
    strap treats that value as "not bootable" without the AN_BootError alert.
  **Last C7/C10 gaps (2026-11-10)**:
  - Writes through a FINDINPUT handle (`.write`, `src/dos/handler.s`): a read state (`SS_*`) gets a write state at
    its first WRITE (`ws_openold` on SS_HEADER, `ws_seek` to SS_POS, the shared lock and the volume kept), stored in
    `SS_WS`; READ, SEEK and END of that handle then go to the write state, and END closes it (`hnd_wsend`, shared
    with the END of a write state) before freeing the read state.
  - Close of a file whose volume is out of its drive: `hnd_gtab` gates END like READ/WRITE/SEEK (218), and
    `dos_pktretry` treats END as a FileHandle action ("in unit  n", Res1 0); on Cancel it rewrites Arg2 to −1 and
    resends, and `hnd_gate` lets such an END through so the handle is freed with nothing written (disk-change
    §2.4.1 point 6). Retry with the disk back closes the file normally.
  - `dos_startmounts` (`src/dos/dos_lib.s`, called by the Initial CLI after `dos_boot_assigns`): every DLT_DEVICE
    node without a task whose dn_Startup is a FileSysStartupMsg (above 255; SER:, PAR:, CON: … hold 0..2) gets its
    handler through `bcpl_starthandler`, under DOS_HSEM like `dos_resolve` (rom-filesystem §1.4).
  - VSprite VSTART (`src/graphics/gels.s`) = clipped top + View DyOffset, no ViewPort DyOffset, no LACE halving.
  **File system stacks (2026-11-12)**: `FS_STK` (`src/exec/boot.s`, the DF0:-DF3: handlers) and `SH_FSSTACK`
  (`src/dos/bcpl.s`, partitions) are 3,072 bytes instead of 4,096; measured deepest use 1,687 bytes (the handler's
  own "You MUST replace volume" requester).
  **Default disk window and icons without position (issue #39, 2026-11-12)**: workbench-task §8.6. A window
  opened for an object without DrawerData is 50, 50, 400 × 100 (`WB_DEFLEFT`..`WB_DEFH`; it was an invented
  10, 20, 400 × 120). Each volume record keeps `VE_GEO`, the last geometry of the window of a disk without
  Disk.info: `wb_keepgeo` stores the window's LeftEdge/TopEdge/Width/Height there, or in the DrawerData of a disk
  with one, when a disk window closes, and the next open comes back to it while the volume's icon lives.
  `wb_placeicons` gives every icon read without position (NO_ICON_POSITION) a place after `wb_loadicons` (also
  in `wb_reload`): 96-pixel columns from the left with no right-hand limit, in each the icons whose span
  [X, X + w] meets the column taken by increasing Y from y = 0, a gap of h + 11 needed, the slot taken at y = 0 or
  when it fits in the visible height, X = x0 + (96 − w) / 2; positioned icons are never moved. The position goes
  into the object only (not written to the `.info`), and such icons are drawn once placed (`wb_loadicons` draws
  only those with a position). It replaces a grid of 80 × the reading index that ignored the other icons.
  **Workbench drawer records on demand (2026-11-12)**: `WBS_DRAWERS` (`src/dos/workbench.s`) is a table of
  `WB_MAXDRAWERS` pointers; a closed drawer points at `WBS_DRCLOSED`, one shared all-zero record (DR_WIN 0), so the
  loops over every drawer and `wb_window` keep working unchanged. `wb_opendrawer` allocates a record (MEMF_CLEAR) for
  the slot it takes, `wb_drfree` gives it back when OpenWindow fails and at the end of `wb_closedrawer`.
  Since 2026-11-13 `WBS_LEFT` is the same kind of table: 8 pointers, a left-out record (`LO_SIZE`) allocated when an
  icon is dropped on the backdrop and freed when it goes back; a free slot points at `WBS_DRCLOSED` too (assembly-time
  check `LO_SIZE <= DR_SIZE`).
  **Data loops (2026-11-12)**: `exec_CopyMem` (`src/exec/io.s`) copies equal-parity ranges in unrolled 32-byte
  blocks (a 16-bit `dbra` with a carry into the high word), then 16/8/4/2/1 bytes taken from the low bits of the
  size, so it still uses d0/d1/a0/a1 only and no stack; CopyMemQuick clears the two low bits of the size and joins
  it. It returns a0/a1 just past the copied bytes, and the file system (`ofs_read_file`, `ofs_stream_read`,
  `ws_write`, `ws_read`), LoadSeg's reader (`ls_rdbytes`) and trackdisk's cache copy call it directly (`jsr`,
  never the LVO, so a SetFunction of CopyMem sees what it saw before) instead of their byte loops. `td_decode_track`
  unrolls the data checksum and the decode by four with the MFM mask in a register; the block checksum of
  `ofs_stream_read` is unrolled by four; AllocMem's MEMF_CLEAR writes a zero register (`clr.l` reads the long
  first on a 68000) in 32-byte blocks. Checked by `tests/copymem_test.py`, `tests/allocmem_clear_test.py` and
  `tests/td_decode_test.py` (unicorn, 68000 model) and timed by `tests/fsperf_probe.sh`.
  `td_encode_track`'s clock pass takes the last bit of the previous long through X (`lsr` then `roxr`) and the clock
  bits as `~(neighbours | MFM_MASK)`, without immediates (byte-identical tracks: `tests/td_encode_test.py`).
  The production ROM no longer copies console output to the serial port: `con_dowrite`'s mirror, the echo of typed
  keys in `con_echo` and `con_putc` are under `ifeq PROD` (the development ROM is byte-identical). The polled UART at
  9,600 baud was about half of the CPU time of console output (PC profile), and 1.3 has no such copy. Serial input
  to the console handler is unchanged. Probes run on the production ROM print on SERDAT themselves.
  **Menu flags at activation, MrgCop without CopList, async line blits, getvec, PCPROF (2026-11-12)**:
  REMAINING-WORK C3, C4, A7, D8.
  - `it_setactive` (`src/intuition/screens.s`) calls `mn_actclr` (`menus.s`) before setting WINDOWACTIVE: the new
    active window's menus lose MIDRAWN, their items MENUTOGGLED/HIGHITEM/ISDRAWN, their sub-items
    MENUTOGGLED/HIGHITEM, as when a menu opens.
  - `gfx_MrgCop` returns before touching the View's lists when it collected no stream.
  - `dl_fast` (`src/graphics/draw.s`): for a layered RastPort (after the direct path, which SuperBitMap layers skip),
    a non-COMPLEMENT line without ONE_DOT of 4..1023 major steps whose ends lie in one usable ClipRect (raw bounds,
    and the clipped bounds of a visible one) is drawn with `dr_ctx`, `dr_crset` and one `lb_core` blit, then the
    RastPort is updated as after the unclipped engine in a layer (cp, FRST_DOT, pattern counter − 2M). A line
    refused before the context is set up returns to the generic path untouched; one refused after it goes to
    `dr_line` with that context, followed by gfx_Draw's own update. A layer between BeginRefresh and EndRefresh
    (LAYERUPDATING) skips `dl_fast`: its damage ClipRects rarely hold a whole line. The generic Draw no longer waits
    for the blitter on entry: `ln_draw` and `ln_rect` wait before their CPU work.
  - Semaphores on the line path: `dr_ctx`/`dr_end` take and give the layer lock, `gfx_tryblitter` and
    `gfx_DisownBlitter` the blitter, inline under Forbid when uncontended (free, held once, nobody queued), exec's
    Obtain/Release otherwise. `gfx_tryblitter` and ScrollRaster's blit count themselves in BlitLock.
  - `lb_core` (`src/graphics/draw.s`) ends with DisownBlitter without waiting for the last plane; `ln_draw`
    waits for the blitter before its CPU walk, the other CPU engines already did (`db_wait`). `db_enter` accepts a
    plane below ExecBase MaxLocMem as chip RAM (no TypeOfMem per blit); `gfx_Draw` sends a SuperBitMap layer
    straight to the generic path (`dr_directdraw` used to lock the layer, then give up). Since 2026-11-12 it also
    computes BLTSIZE and BLTAPT once per line and each plane's minterm and address before `db_wait`, so only the
    register writes fall between two plane blits (Lines 416 → 420 lines/s).
  - Since 2026-11-13, `gfx_Draw` into a layer without ClipRects, without a SuperBitMap and locked by the caller
    (BeginRefresh with an empty damage) only moves cp and lowers the pattern counter by M once, as the generic
    path does when nothing is drawn (FRST_DOT kept). `gfx_solidline_dma` keeps CON1/APT/SIZE in registers and
    computes each plane's CON0 before waiting for the previous plane; `dr_directdraw` inlines Forbid/Permit
    (Permit's vector only when a reschedule is due); `bt_blit` has no size threshold (Clock: refresh pass 2
    12.4 → 6.8 frames).
  - `br_blit` (BltBitMapRastPort, since 2026-11-12): a source whose phase in its word does not exceed the
    destination's goes to the blitter too (B shift = destination phase − source phase, source pointer at its first
    word); the bits shifted in from the previous word fall under the first-word mask. Clock's resize copies took
    the CPU rows before (release to last refresh 48.4 → 44.5 frames). Since the evening of 2026-11-12, any minterm
    (BLTCON0 = USEB|USEC|USED with LF = minterm & $F0 | $0A: where the A edge mask is 0, D = C), and a larger source
    phase by a descending blit with B shifted left by source − destination phase, the edge masks swapped and the
    pointers at the last word. When the source's last pixel lies one word further than the destination's, the blit's
    right-edge mask stops at the last column the fetched words can fill and the 1-15 columns left (`RB_STRIP`) go
    back to the CPU engines: `br_blit` rewrites the caller's saved sx/dx/width and reports "not handled", after
    `db_leave` waited for the blit. `tests/bltrp_probe.sh`: every pixel of 800 copies (minterm $C0 for all 16 × 16
    phase pairs, $30/$60/$80/$E0 every third phase). A source plane beyond the source's depth or NULL reads as 0 and
    -1 as 1, as in the CPU engines: such a plane is blitted with B off, BLTBDAT = $0000 / $FFFF and a B shift of 0
    (shifted, the constant mixes with the previous B word: wrong bits under emulation). Deluxe Paint's 1-plane
    toolbox images onto its 5-plane screen went to the CPU row by row. Since 2026-11-18, a blit whose edge masks are
    both $FFFF, with no shift, and whose minterm gives the same result for both values of the destination (copy
    $C0, inverted copy $30, clear, set) runs as A -> D (BLTCON0 = USEA|USED, LF = $F0/$0F/$00/$FF): no C fetch, two
    DMA cycles per word instead of four. Fantavision restores its full-screen background with such copies
    (20 words x 200 rows, 1-5 planes) on every frame of a movie; the Dinosaurs loop went from 117.0 to 101.5 s
    side by side with the previous ROM (the real 1.3: 58 s alone, against 90.1 s before).
  - `dr_directdraw` (`src/graphics/draw.s`) refuses a BitMap of more than two planes before it takes the layer lock
    and walks the ClipRects (it refused it after them): a 5-plane screen paid that walk on every Draw before
    `dl_fast` did it again. `tests/fvperf_probe.sh` (the calls of a vector animation player on a LORES 5-plane
    screen, emulated time, plane fingerprints): 400 Draws 666 -> 553 ms, pixels identical; the real 1.3 takes 288 ms.
  - Draw on a layer (`gfx_Draw`, 2026-11-18): a BitMap of more than two planes skips `dr_directdraw` altogether;
    `dl_quick` then draws, in registers and without the drawing context, the line `dl_fast` would draw as one blit
    when both ends lie in one visible ClipRect that lies inside the layer and the BitMap, the layer lock is free or already
    held (a contended lock, a hidden ClipRect, a SuperBitMap or refreshing layer, COMPLEMENT and ONE_DOT go on to
    `dl_fast`, nothing changed). Same blit as `lb_core` and same RastPort update. `db_enter` acquires the blitter with
    `gfx_tryown`, which does not wait for it to be idle (every engine behind `db_enter` waits before programming a
    blit and before touching the planes): a line's set-up overlaps the previous line's last plane; `gfx_tryblitter`
    (area, 2-plane direct path) still waits. `tests/fvperf_probe.sh`: 400 Draws 553 -> 399 ms (real 1.3: 288 ms),
    test M (moved outlines, pens 1..20, dashed LinePtrn) gives the real 1.3's fingerprint on all five planes;
    `tests/drawcheck.s` output identical.
  - BltTemplate's blitter path (`bt_blit`): with no shift and a minterm where a template 0 keeps the destination
    (JAM1, COMPLEMENT), the template goes through A, whose edge masks then fall on the destination columns, and B
    is the constant 1 (A, C, D instead of B, C, D; JAM2 writes template 0s, so it keeps B with A as the edge mask).
    AreaEnd composites its word-aligned mask this way: `tests/fvperf_probe.sh` 50 filled polygons 1420 -> 1303 ms
    (real 1.3: 1008 ms), fingerprints unchanged; `tests/drawcheck.s` output identical.
  - AreaEnd's edge passes on the blitter (`ae_dmawalk` / `dw_line`, `src/graphics/area.s`, 2026-11-18): while AreaEnd
    owns the blitter the list holds polygons only, so pass 1 (one XOR point per row of [top, bottom[) and pass 3
    (whole edges set or cleared from their start) walk it in registers and program one line blit per edge, the
    mask's constant channels (edge masks, C/D modulo) written once per pass. They used to go through
    `gfx_solidline_dma` with a twelve-register save per edge, on a stack and a frame in memory the line DMA competes
    for; `gfx_solidline_dma` lost its crossing mode and only serves Draw. Same blits as before:
    `tests/fvperf_probe.sh` 50 filled polygons 1303 -> 1029 ms (real 1.3: 1008 ms), fingerprint unchanged;
    `tests/garea_probe.s` output and `tests/drawcheck.s` output identical.
  - `dl_quick` with fewer memory accesses (2026-11-18): the layer lock and the blitter are taken under one Forbid and
    given back under another (two Permit calls per line instead of four, no `gfx_tryown`/`gfx_DisownBlitter` call);
    the ends are tested through their smaller and larger coordinates, so a ClipRect costs four comparisons, and it is
    that visible ClipRect which must lie inside the layer and the BitMap (a line in a ClipRect that does not goes on
    to `dl_fast`); the CHIP test of the planes keeps MaxLocMem in a register; the plane loop waits inline and builds
    BLTCON0 in a register instead of the stack. On a 5-plane screen most of these accesses wait behind the previous
    line's last plane. Same blits: `tests/fvperf_probe.sh` 400 Draws 399 -> 326 ms (real 1.3: 288 ms), moved outlines
    395 -> 325 ms, fingerprints unchanged; `tests/drawcheck.s` and `tests/garea_probe.s` output identical.
  - RegionRectangle pool (`rp_alloc` / `rp_free` / `gfx_rpflush`, `src/graphics/regions.s`): the 16-byte blocks of
    region nodes and Region headers freed by graphics are kept (at most 128, 2 KB; `GFX_RPOOL`/`GFX_RPOOLN` in low
    RAM) and handed out again before exec is asked, under Forbid; each one is a genuine AllocMem(16) block, so a
    FreeMem of one stays correct, and exec's AllocMem empties the pool after a failure (beside `td_lowmem`). A menu box
    or a layer move made dozens of AllocMem/FreeMem walks of a fragmented slow-RAM free list: `tests/layerperf_probe.sh`
    300 menu-like CreateUpfrontLayer/DeleteLayer 1,817 -> 1,593 ticks (-12 %), 300 MoveLayer 701 -> 600 (-14 %).
    Workbench idle: 512 bytes held. Region results are unchanged (`tests/gregion_probe.sh` identical but for its
    allocation log and its injected AllocMem failures, which a pooled block now satisfies).
  - Layer rebuild (`src/graphics/layers.s`): a new SMART layer's visible ClipRects get no temporary backup (it had
    nothing to receive: phase B clears them, `.pb_new`); a moved SIMPLE layer is no longer damaged and cleared in
    phase B, which `lr_dmgall` and `lr_clrall` of MoveLayer already do. `br_blit` takes planes below ExecBase
    MaxLocMem as chip RAM like `db_enter` (no TypeOfMem walk per plane). `tests/layerperf_probe.sh` (screen and damage
    identical): menu-like 1,601 -> 1,403 ticks, MoveLayer 599 -> 493.
  - One-byte writes (`dos_bufwrite`, `src/dos/dos_lib.s`): a byte for one of our FileHandles whose buffer has room
    and that needs no console flush is appended with four registers saved instead of the whole path; BCPL
    `testflags` skips SetSignal when none of its signals is pending (clearing nothing changes nothing). C:Type of 400
    lines 35.16 -> 32.9 s; `tests/contype_probe.sh` also checks the same Type redirected to a file (REDIRECT OK).
  - SMART layer backups (`lr_allocbm`/`lr_fill`, `src/graphics/layers.s`) are allocated without MEMF_CLEAR: `lr_fill`
    copies the old contents and writes pen 0 itself (blitter, minterm 0) on the parts that have none, the
    enlargement and old hidden parts without a backup; only the BitMap header is zeroed, and the alignment margins
    outside the ClipRect bounds are never read. The region block pool (`rp_alloc`/`rp_free`) forbids inline and
    calls Permit through its vector only when a reschedule is due. layerperf menu-like 1,405 -> 1,277 ticks (-9 %),
    MoveLayer 493 -> 450 (-9 %), C:Type 32.88 -> 31.94 s. `tests/layerbak_probe.sh` fills free memory with $A5 and
    hashes every pixel of two SMART layers through ReadPixel after SizeLayer, MoveLayer, Behind/Upfront and an
    out-of-memory MoveLayer: same lines as v0.2.54.
  - Task held (`docs/analysis/task-held-v34.md`): `proc_create` puts `dos_trap` in every process's tc_TrapCode. It
    shares exec's handler layout ([d0-d2/a0-a1][trap number][frame]) and its pieces, split out of `exc_default`:
    `exc_diag` (serial report), `exc_guru` (Guru, reboot or hold) and `exc_touser` (rewrite the frame, any CPU
    format, so the RTE resumes in user mode at a given PC). User-mode faults of a process with pr_WindowPtr other
    than -1 resume in `dos_taskheld` with the trap number on their stack: the "Software error - task held" requester
    (`vr_req`) until Cancel, then the same Guru as exec's path.
  - Boot CLI prompt: `sh_make_cli` sets cli_Prompt to `%N> ` and the boot loop prints it through `cli_fmtprompt`
    (shared with `rcli_prompt`), so the boot CLI shows `1> ` as on 1.3 and honours Prompt; `> ` stays only as the
    fallback when its CLI structure could not be allocated.
  - ScrollRaster in a layer with a horizontal move: ClipBlit within one RastPort re-sorts the layer's ClipRects
    (`cb_sort`), so `sr_move` reloads DC_FIRST from the layer afterwards; the strip fill had walked from the stale
    head and left vacated columns of the ClipRects sorted before it unfilled (`tests/graster_probe.sh` "L d", 0 FAIL).
  - ScrollRaster (`.sc_blit` in `sr_vert`): the masked B, C, D blit runs only on the partial edge words; the whole
    words between them are copied A → D ($09F0), half the blitter cycles. One or two words: one masked blit as
    before. `tests/scrollpix_probe.sh` compares 160 scrolls (edges 0-31, widths 6 to 320, dy ±1 to ±9) with a
    reference ROM.
  - Text (`.tx_str`, JAM2): a plane where pens A and B agree (m1 = 0) gets the pen byte whatever the glyph; the
    glyph walk is skipped, the first byte keeps the zeros the shifted walk brings in from the left (the left-edge
    restore ORs into them).
  - Trace build `BLTTRACE` (never in dev or prod; `BTRACE` in `exec.i`): calls and pixels of each copy path
    (br_blit entered / phase strip / blitter / br_copy / generic CPU, BltBitMap entered / solid / one-BitMap CPU /
    distinct CPU) in a table whose address is the long at `$7E0`, allocated on first use.
  - Menu boxes (`mn_save` / `mn_restore`, `src/intuition/menus.s`): 1.3 swaps a box with the screen
    (intuition-input-menus §0 point 5), so the windows under it keep their pixels and get no REFRESHWINDOW. Ours are
    layers, whose deletion cleared and damaged the SIMPLE_REFRESH layers they covered: a Deluxe Paint III picture
    lost everything under each menu (the real 1.3 keeps it, black-box comparison 2026-11-12). The screen pixels under
    an item or sub-item box are now saved in CHIP memory before its layer is created and put back after DeleteLayer
    (all the screen's layers stay locked during the menu), and the damage the deletion gave the layers that had none
    is dropped (`IB_MENUSAVE`, `IB_SUBSAVE`). Without CHIP memory for the save, the box behaves as before.
  - BCPL getvec (`rt_getvec_raw`, `g_getvec`, `src/dos/bcpl.s`): (n+2)×4 bytes for any n ≥ −1, 0 with pr_Result2
    103 otherwise and on failure (dos-memory §1.1).
  - Trace build `PCPROF` (never in dev or prod): CIA-B timer A at about 1 kHz, `int6_dispatch` stores the
    interrupted PC into a 16K-entry ring whose pointer is at `$7E0` (index word at `$7E4`); dump it with gdb and map
    it with the vlink map (`make BUILD=build/prof VASMDEF="-DPROD=1 -DPCPROF=1" KICK_ROM=build/kick13-prof.rom kick`).
  **Merged PRs #37, #36, #38 (2026-11-11, warpdesign)**: audits in `docs/audit/pr-3[678].md`.
  - #37 (`src/exec/tasks.s`, `boot.s`): AddTask builds the initial frame below a non-zero `tc_SPReg` (arguments
    placed above it survive; 0 keeps the `tc_SPUpper` path of our own callers), and the Initial CLI runs at
    priority 0 as on 1.3. Tests `make test-exec-taskargs`, `test-exec-clipri`.
  - #36 (`src/intuition/screens.s`, `src/graphics/draw.s`): BORDERLESS windows keep an explicitly requested title
    and system gadgets (drawn, refreshed, clickable over the ten-line box), BorderTop follows the screen font;
    same-position BltBitMap reduces its minterm to clear/set/invert, and `br_blit` copies disjoint word-aligned
    CHIP RastPort rectangles with the blitter's B shift after checking bounds, planes and aliasing. Tests
    `make test-intuition-borderless`, `test-graphics-copymin`.
  - #38 (`src/exec/interrupts.s`, `src/intuition/menus.s`, `menucache.s`, `draw.s`, `layers.s`): AddIntServer keeps
    an existing chain whose `iv_Code` a program wrapped (`iv_Data` non-zero = chain); menus are drawn with the
    window's DetailPen/BlockPen and the screen font, composed in a CHIP staging bitmap, and a held-menu session
    keeps validated plain-text surfaces (`mn_cache_*`); `bb_copy` routes disjoint `$C0` BltBitMap copies through
    BltBitMapRastPort; layer backups and Text's line buffer prefer CHIP. Tests `make test-exec-irqchain`,
    `test-graphics-textcompose`, the menu tests.
  **Patterned lines, EXTER chain, CoolCapture, OpenLibrary flags, 286 (2026-11-11)**: REMAINING-WORK C7, C10-C12,
  C14, issue #35.
  - Patterned lines (`lb_core`, `src/graphics/draw.s`): LinePtrn goes to BLTBDAT after BLTCON1, whose BSH is the
    pattern bit of the first pixel (LN_PH; for a clipped piece linpatcnt − its major BitMap coordinate + C); Agnus
    then steps down one bit per pixel like `ln_plot`. ln_blit and ln_cblit no longer require LinePtrn = $FFFF.
  - EXTER (`src/exec/boot.s`): ciab.resource's `cia_server` is added to the INT6 chain at priority 0 through
    AddIntServer, from an Interrupt allocated in RAM; INT6 used to be an exclusive vector whose `iv_Data` held the
    ciab base, which a program's AddIntServer replaced.
  - CoolCapture (`cool_call`, `src/exec/boot.s`): user mode, USP = top of a 4 KB AllocMem'd stack, interrupt mask
    unchanged; Supervisor() with a routine that drops its exception frame (6 bytes, 8 when `CPU_FMT`) returns to the
    coldstart, which frees the stack.
  - OpenLibrary (`src/exec/library.s`) ends with `tst.l d0` so the caller's flags describe the result.
  - dos (dosmisc probe against 1.3): Delay with a negative count waits DL_MAXTICKS (`dos_fn_delay`); DISK_INFO puts
    `HC_LOCKS` in id_InUse (`src/dos/handler.s`); LoadSeg fails a hunk whose size has bits 31-30 = 11 with 103
    (`src/dos/loadseg.s`).
  - timer.device TR_GETSYSTIME sets `ln_Type` NT_MESSAGE on its quick path (exec-messages-io §8a, IO5).
  - File system (`src/dos/handler.s`): when "You MUST replace volume" is cancelled with packets queued, `HC_CX286`
    makes the first READ/WRITE among them end with −1 / 286 (disk-change §2.4.2); the flag drops once the queue is
    empty.
  **Clipped line pieces on the blitter, SoftInts queues (2026-11-10)**: REMAINING-WORK A7, C5.
  - `dr_line` (`src/graphics/draw.s`): a piece of a line clipped by a ClipRect no longer goes to the CPU walk
    (`ln_draw`) when the blitter can draw it. `ln_cblit` takes the piece's first and last major steps [ks, ke] from
    the ClipRect bounds on both axes (minor position after k steps j(k) = (2m.k + M) / 2M), its start pixel and its
    error term e0 + 2m.ks − 2M.j, and hands them to `lb_core`, the line-mode set-up split out of `ln_blit`
    (first pixel, error term, length). `tests/lineclip_probe.sh` gives the same plane fingerprints as the previous
    ROM, patterned and solid; solid clipped lines 1,347 → 395 ticks. Workbench 1.2 Lines: 93 → 274 Draw calls per
    emulated second (431 on 1.3).
  - Software interrupts (`exec_Cause`, `softint_server`, `src/exec/execmisc.s`): the private FIFO list at $758 gives
    way to ExecBase `SoftInts` (`EB_SOFTINTS` $1B2, five 16-byte SoftIntList, priority −32 first). Cause queues at
    the tail of the list chosen by `LN_PRI and $F0` as a signed byte, clamped to −32..+32 (1.3 writes outside the
    array beyond); the server unlinks the head of the highest non-empty list under INTEN masking and rescans from
    the top after each call (exec-scheduling §8). `tests/sched_probe.sh` "SP ORD": CEBDFA (the previous ROM: ABCDEF).
  **Run on the caller's stack (2026-11-09)**: Execute (`bcpl_execute`, `src/dos/bcpl.s`) starts C:Run through
  `rc_here`: the 600-long command stack is carved out below the caller's SP instead of a getvec block, as 1.3 runs Run
  on the calling process's stack. Only when SP is on the process's own stack and at least the stack plus 512 bytes
  are left above tc_SPLower; otherwise runcommand's allocated stack. Run uses about 470 bytes of it (pattern-filled
  stack); a Workbench Shell's System/CLI keeps 1,208 bytes below.
  **Keys of a non-console active window are dropped (2026-11-08)**: `console_input_handler` (`src/exec/console.s`)
  no longer converts a RAWKEY into the shared read buffer when intuition's active window is not a console unit
  (console-keymap-v34 §6.4); before, they waited there for the next console opened (a later AmigaShell showed them).
  With no active window at all the key still goes to the buffer for the window-less readers.
  Then the gameport VBlank server rewrites POTGO `$0F00` every frame through `WritePotgo` (inline DISABLE/ENABLE,
  callable from interrupts) and reports the middle button (`$6A`); `OpenScreen` Height ≤ 0 and the Workbench screen
  follow NormalDisplayRows (200 lines on NTSC), and the pointer is bounded by `PTR_YLIM` (`src/exec/gameport.s`,
  `potgo.s`, `src/intuition/screens.s`, `pointer.s`).
- **Already-specified LVOs implemented (lot 1, 2026-11-02)**:
  - graphics (`graphics_lib.s`, `area.s`): `InitView`, `InitVPort`, `GetColorMap` (32-entry default table) /
    `FreeColorMap`, `FreeCopList` (shared with `FreeVPortCopLists`), `FreeCprList` (frees our single-block View
    list), `WaitBOVP`, `BltPattern` (the AreaEnd/Flood mask renderer `mk_render`, bounded by `MK_COLS`; NULL mask
    = RectFill without outline), `ScrollVPort`. `MakeVPort` now applies RasInfo `RxOffset`/`RyOffset`
    (`gfx_scrollpar`: DDFSTRT, BPLCON1, modulos, plane offset, graphics-display §4.4) and `ScrollVPort` patches
    the same MOVEs in place in the fragment and the displayed list (`gfx_fragmst`, shared with `SetRGB4`).
    `SetRGB4` returns 0/-1, writes COLORn when vp is NULL and preserves d2/d3.
  - intuition (`pointer.s`, `screens.s`, `intuition_lib.s`): per-window pointer (`SetPointer`/`ClearPointer`,
    Window $4A-$51, `it_ptrapply` on activation and when the active window closes, `IB_PTRWIN` selects the
    offsets used by `it_ptrmoved`); `LockIBase`/`UnlockIBase` (7 semaphores in IntuitionBase); `CurrentTime`
    on the IntuiMessage clock (`it_now`); `Intuition()` reading its list on the stack; `OpenIntuition` = Open
    with the open count frozen at 1; `AlohaWorkbench` + WBENCHOPEN/WBENCHCLOSE through "WBenchPort"
    (`it_wbmsg`); `CloseWorkBench`, `WBenchToFront/Back`, `MoveScreen` (fields only: we display the front screen
    alone), `MakeScreen`, `ActivateWindow`, `RefreshWindowFrame`.
  - layers `FattenLayerInfo`/`ThinLayerInfo` (fatten count, flag, extra_size; no extra buffers), console
    `CDInputHandler` (returns 0), dos `WaitForChar` (ACTION_WAIT_CHAR, served by `conwin`).
  - Tests: `tests/bltpat_test.s`, `tests/imisc_test.s`, `tests/lmisc_test.s` (run with `tests/garea_probe.sh`);
    `gdisp_probe` and `iscr_probe` give the spec's values for the functions above.
- **Lot 2 specs implemented (2026-11-02)**:
  - exec scheduling (`tasks.s`, `interrupts.s`, `execmisc.s`, `semaphores.s`, spec exec-scheduling-v34): real
    `Schedule`/`Reschedule`/`Switch`/`Dispatch`/`ExitIntr`/`Exception` vectors on the scheduler paths (Wait goes
    through -54, Permit/Enable/Reschedule through -42, RemTask(self) through -60, the interrupt exit joins the
    Schedule body), `tc_Launch`/`tc_Switch` hooks, task exceptions in user mode, the SAR flag (formerly
    "AttnResched"), V34 message semaphores `Procure`/`Vacate`, `SumKickData`, a polling serial `Debug` monitor
    (`r`/`g`). Kept: our 4-tick round-robin (the server sets TQE + SAR), Signal's "woken > current" rule.
    `EB_INTSVL` moved out of KickMemPtr ($222 -> $230).
  - trackdisk (`trackdisk.s`, spec trackdisk-raw-changeint-v34): `TD_RAWREAD`/`TD_RAWWRITE` (disk.resource
    `GetUnit`, no sync, optional INDEXSYNC through the FLG relay), real `TD_SEEK`, `TD_GETDRIVETYPE` (3.5"),
    `TD_REMOVE`, `TD_ADDCHANGEINT`/`TD_REMCHANGEINT`; disk change counts and causes the interrupts on removal and
    insertion (count = 1 after a boot with a disk). Still synchronous (no unit task): changes are seen on each
    command and by the handler's 1 s `TD_CHANGESTATE` poll. CMD_RESET/STOP/START/FLUSH return -3. A zero-length
    CMD_WRITE still loads its track and marks it modified (the next UPDATE writes it, as on 1.3); write
    precompensation starts at track 81 (probed).
  - keyboard.device / input.device (`kbddev.s`, `input.s`, `gameport.s`, spec keyboard-input-devices-v34): full
    command tables, 31-entry event ring with `$7D` overflow, 13-byte READMATRIX, NUMERICPAD qualifier, KDAT reset
    pulse; input `IND_SETMPORT`/`SETMTYPE`/`SETMTRIG` replay the gameport GPD_SETCTYPE/SETTRIGGER sequence and
    move the system mouse to port 0 or 1 (`gp_mousesrc`); STOP/START/RESET suspend the system mouse only.
  - resources (`cia.s`, `potgo.s`, `diskres.s`, `misc.s`, spec resources-v34): cia base in the 1.3 layout
    (pending mask, IntVector array at $40), real `SetICR`, disabled flags kept pending; `AllocPotBits` grants the
    OUTxx bits too, `WritePotgo` masks against the shadow; disk.resource `AllocUnit` returns `$FF`, `GiveUnit`
    deselects the drives; versions 34.1.
  - dos (`dos_lib.s`, `shell.s`, spec dos-exit-packets-v34): `Exit` returns to pr_ReturnAddr-4 with d0 = code
    (RemTask when there is no return point); `GetPacket`/`QueuePacket` stay null (the spec's safest option); the
    shell sets `cli_Result2` after a command, and treats code -1 like a command that could not be loaded
    (script abandoned whatever FailAt, cli_ReturnCode 0; pr_Result2 0/205/218: "Unknown command <name>" and
    cli_Result2 0, any other: "Unable to load <name>: <error>" with cli_Result2 kept; probed on 1.3).
  - intuition ghosting (`gadgets.s`, `menus.s`, specs intuition-gzz-v34 §6.4 and intuition-input-menus-v34 §3.5):
    a GADGDISABLED gadget is ghosted at every rendering of its list (pattern $4444/$1111 in the window's
    BlockPen, the screen's for a SCRGADGET, BPen 0, JAM1, over its inclusive box, origin = its layer; SysInfo's
    cache buttons on a 68000); OnGadget/OffGadget redraw from the gadget to the end of the list, without erasing.
    Disabled menu titles and items use the same pattern in the menu window's BlockPen, rotated so that its x phase
    is the screen's (`mn_ghost`); test `tests/ghost_test.s`.
  - Blitter masks (issue #15): graphics init sets BLTAFWM/BLTALWM to $FFFF. Our drawing uses the CPU, so nothing
    else wrote them; the 1.3 blits leave them at $FFFF (inferred: Kefrens Desert Dream draws its spaceship with
    blitter lines without setting the masks, and shows it on 1.3).
  - Workbench Shells (issue #13, spec dos-cli-v34): Execute closes the "*" output it opened once the CLI has read its
    input to the end, so EndCLI closes a Shell window; the boot CLI ends after the startup-sequence's EndCLI
    (`rcli_free` + RemTask), so the first Shell is number 1; console.device CloseDevice unhooks the reads still
    pending on the closing unit (Newcon-Handler closes without AbortIO, its request lived on its dead stack);
    proc_create copies the process name into its own tc_MemEntry block, followed by room for a segarray that dos
    CreateProc uses (`PRX_*` in dospkt.i), so RemTask frees both. One Shell open + EndCLI cycle now leaves 48 bytes
    (1.3: 56); the first one also caches L:Newcon-Handler (7.5 KB, dn_SegList). Open: a Shell costs ~52 KB here
    against 33-40 KB on 1.3 (4 KB stack margin per BCPL process, smart-refresh backdrop and drawer windows).
  - Boot console handler and initial CLI (2026-11-05): `conhandler.s` delivers a READ line ending with LF (Return is
    stored as LF, a typed LF is ignored, the echo is still CR LF), like the CON: handler; BCPL readers such as c:Ask
    read up to LF. When the initial CLI ends (EndCLI in the startup-sequence or typed at its prompt), `shell.s`
    closes its console FileHandle through dos Close (pending output written, write buffer, read buffer and
    FileHandle freed, END sent: the window closes). Its BCPL global vector is kept: CreateProc copies the creator's
    pr_GlobVec, so the Workbench and the processes created from the initial CLI run on it. The console handler
    process has a 2,048-byte stack (`CON_STK`, boot.s); it stays alive at idle because processes hold its port as
    pr_ConsoleTask ("*") and DOS_CONPORT.
  - Boot console line editing (2026-11-05): the READ of `conhandler.s` edits the pending line as the CON: handler
    (`conwin.s`) does: Backspace/Ctrl-H drops the last byte (echo BS, space, BS) and never goes past the start of the
    READ, Ctrl-X drops the whole pending line (one rubout per byte), Ctrl-\ ends the READ with 0 bytes (end of file;
    the pending bytes are dropped), CSI sequences (cursor, function, Help keys) are skipped up to their final byte,
    other control bytes are ignored. The READ returns as soon as its buffer is full (a key typed past it was echoed
    and lost before). Echo goes through `con_echo` (serial mirror, window, screen). `conwin.s` gained Ctrl-X too.
  - Stacked ViewPorts (issue #19, graphics-display §4.3/§5): a fragment holds MOVEs and 3-entry pseudo-WAITs
    relative to the top of its ViewPort (lead-in L0 with planes off, top + BPLCON0 on, bottom + BPLCON0 off; DIW
    open from line 5 to $140) plus a header where MrgCop records where it landed. MrgCop turns the pseudo-WAITs into
    WAITs on View.DyOffset + vp.DyOffset + v (capped at MaxDisplayRow - 1) and sizes the master list to the
    ViewPorts (size kept in the long before it, for FreeCprList). ScrollVPort/SetRGB4 patch the master through the
    header. Our internal Views (boot screen) now carry InitView's offsets. Since 2026-11-10 the streams of all
    ViewPorts are merged by line (see "MrgCop merges by line").
  - Hardware sprites (custom-chips §4.1): GetSprite/FreeSprite use the public GfxBase SpriteReserved byte (pick -1
    = first free from 0; intuition takes 0 for the pointer); GfxBase->SimpleSprites points to gb_SprSS. MoveSprite
    halves x for a HIRES ViewPort and y for a LACE one, adds the ViewPort's then the active View's offsets, clamps
    VSTART to 21, writes POS/CTL into the sprite data (CTL bits 3-7 kept), moves the partner of an attached pair,
    and points the SPRxPT MOVEs of the loaded lists (both frames) at the data or at the empty sprite (hidden
    ViewPort, y past DHeight) through gfx_sprptr. ChangeSprite = new data + MoveSprite.
  - VSprites (gels.s gel_vsprites, called by DrawGList with its ViewPort, spec graphics-gels-v34 §5.8): usable
    sprites = GelsInfo.sprRsrvd minus SpriteReserved; nextLine[]/lastColor[] are reset and kept as on 1.3; a pair
    with exactly one free sprite whose partner shows no colours or the same SprColors pointer, else the even sprite
    of a free pair, else VSOVERFLOW (left set); clipped to the RastPort's BitMap (GELGONE outside). vp->SprIns
    (layout in graphics.i) holds, in the fragment format, a segment on the line before the top at copper position
    $40 (SPRxPOS, SPRxCTL, SPRxPT = ImageData, and the pair's colours 17+4p.. when they change) and one on the VSTOP
    line zeroing POS/CTL so the words after the image never re-arm the sprite. MrgCop interleaves that stream with
    the other streams by line; FreeVPortCopLists frees it. The VSprites show after
    MrgCop + LoadView, as on 1.3. Test: tests/vsprite_test.s.
  - HAM and dual playfield (graphics-display §4.2-§4.4): MakeVPort (local frame MV_*) puts HIRES, HAM and DUALPF
    of vp.Modes into BPLCON0 and PFBA into BPLCON2; the depth is capped at 5 unless HAM, DUALPF or EXTRA_HALFBRITE
    (gfx_vpbm2). DUALPF with RasInfo->Next: playfield 1 feeds BPL1/3/5, playfield 2 BPL2/4/6; gfx_scrollri computes
    each one's scroll, modulo and plane offset; BPLCON1 = s1 | s2 << 4, DIWSTOP one pixel shorter when they differ,
    and the playfield whose DDFSTRT is later gets the common one with offset and modulo 2 (HIRES 4) bytes lower. The
    lead-in line is -2 with more than 4 planes (not DUALPF) or more than 3 with SPRITES. ScrollVPort now rebuilds
    the fragment through MakeVPort (header kept) and copies its settings and plane MOVEs into the displayed lists;
    gfx_shfplanes gives each short-frame plane its own playfield's BytesPerRow. Test: tests/hamdpf_test.s.
  - Interlace (graphics-display §4.2-§5.2): a LACE ViewPort counts its fragment lines in interlaced lines (lead-in
    and top doubled, DHeight as is) and MrgCop halves vp.DyOffset + v. BPLCON0 carries the View's LACE bit; with
    View and vp LACE the modulo adds BytesPerRow (gfx_lacemod, also in ScrollVPort). An interlaced View gets
    v_SHFCprList, a word-for-word copy of the long-frame list whose LACE ViewPorts' plane pointers are one row
    further (gfx_mkshf); each list ends with MOVE COP2LCH/L to the other. LoadView publishes gb_SHFlist and the
    sprite MOVEs of both lists; the VBlank server loads gb_SHFlist on short frames (VPOSR bit 15 clear).
    SetRGB4, ScrollVPort and ChangeSprite's list patch reach the short-frame list at the same offset
    (gfx_shfpos). Deviation: ScrollVPort does not reproduce 1.3's frame swap.
  - Several screens on display (issue #19, intuition-screens §5.2/§5.3/§8.3): it_remake chains every screen's
    ViewPort in list order and lays them out in interlaced lines: the front screen whole, each following one cut
    3 lines above the visible screen in front of it or hidden (VP_HIDE); DyOffset = TopEdge; MakeVPort of the
    visible ones, MrgCop, LoadView. it_scrxy picks the first visible screen whose top is at or above the pointer
    (the screen of the window during a gesture) and subtracts its TopEdge. A left click on a screen's title bar
    (left of its depth gadgets, not on a window other than a backdrop) starts a drag (IB_SDRAG): each vertical
    move calls MoveScreen; the pointer handler freezes X and keeps Y at or below IB_YMIN (the grab point, or the
    top of the highest visible screen outside a drag). The View is LACE when a visible screen is (§5.1, a first
    pass of it_remake). The pointer still moves in non-interlaced lines: it_scrpos doubles its Y on a LACE screen
    before subtracting TopEdge, and a LACE screen's drag moves it by twice the pointer delta.
  - Screen system gadgets (intuition-screens §4, §8.1): OpenScreen (sc_mkgads) puts SUPFRONT, SDOWNBACK and
    SDRAGGING Gadget structures at the head of Screen.FirstGadget, then NewScreen.Gadgets; sc_free frees the
    SYSGADGET ones. A left click on the bar layer hit-tests that list (sc_gadat, depth gadgets first): SDRAGGING
    starts the screen drag, a depth gadget is complemented (sc_gadinv) and calls ScreenToFront / ScreenToBack when
    released over it (it_sgadbtn). The depth gadgets' GadgetRender is a 2-plane chip Image (sc_mkimage; LeftEdge
    -1, as the bar draws it) holding the same pictogram, drawn through a temporary BitMap and RastPort; sc_free
    frees it with its gadget. SCREENQUIET screens get none. The bar still draws its pictograms directly.
  - Mouse position fields (issue #18): the input task (`it_setmouse`, before each button event and pointer move)
    writes Screen MouseX/MouseY of the front screen and Window MouseX/MouseY (offsets 14/12) and GZZMouseX/GZZMouseY
    (108/110, minus the borders for GIMMEZEROZERO) of each of its windows. Directory Opus computes the clicked row from
    Window->MouseY; it stayed -1 and its task looped on a negative row.
  - 68010 / 68020 (issue #20): cpu_detect (boot.s) tries MOVEC VBR then MOVEC CACR with the illegal-instruction
    vector pointing at a catch, sets AttnFlags (AFF_68010, AFF_68020) and the low-RAM byte CPU_FMT. Exec keeps its
    exception frames in the 68000 form {SR, PC}: the FRAME_IN macro (exec.i) drops the format word at the entry of
    int1-6 and of EXEC_SVC services (priv_handler), FRAME_OUT puts a format-0 word back before each RTE of those
    frames (interrupt exit, Schedule, dispatcher restore, task exceptions, Debug, svc_rte); Supervisor() hands its
    routine the CPU's own form. priv_handler carries out "move.w sr,-(sp)" and "move.w sr,Dn" for user-mode code
    (privileged on a 68010+, used by EXEC_SVC sites and GetCC). exc_default reads SR/PC at the head of any frame and,
    to hold a task, replaces the whole frame (size by format) with a format-0 one.
  - 68030 / 68040 / FPU (C15, 2026-11-12, `docs/analysis/cpu-fpu-v34.md`): cpu_detect also tries FNOP with the
    line-F vector pointing at the catch and sets AFF_68881 ($10) when an FPU answers; a 68030 or 68040 reads as a
    68020 and any FPU as a 68881, as on 1.3 (AttnFlags $13 with an FPU). On a 68020 or later it writes CACR = enable
    + clear (instruction cache on, CACR 1 read back as on 1.3; a 68040 ignores that bit and keeps 0). With AFF_68881
    the dispatcher saves the FPU state of the outgoing task below its integer context: FSAVE, and when the frame is
    not null FMOVEM FP0-FP7, then FPCR/FPSR/FPIAR and a $FFFF flag word; di_restore reads them back in the reverse
    order and ends with FRESTORE (a null frame resets the FPU, so values never leak into tasks that did not use it).
    AddTask puts a null frame (one zero long) below the initial PC. The FPU instructions are `dc.w` encodings: the
    ROM stays assembled for the 68000. `make kick-a1200` writes the production ROM twice (512 KB) for an A1200/A4000
    ROM socket. `tests/fpuctx_probe.sh <dir> <cpu> [fpu]`: AttnFlags, CACR and two FPU tasks under the quantum.
    init_traps points vectors 2-23 and 32-47 at exc_table (1.3: 2-47 into the ROM) and clears 48-63, which 1.3
    leaves zero and SetPatch fills with its FPU stubs (cpu-fpu §4.3).
  - IDCMP (intuition-input-menus §1.11, §2.4, §2.6): it_setactive sends INACTIVEWINDOW to the old active window and
    ACTIVEWINDOW to the new one (MouseX/Y of the window). it_rbutton: a window active with RMBTRAP when the right
    button goes down gets MOUSEBUTTONS MENUDOWN ($69), and MENUUP ($E9) when it goes up (IB_RMBWIN), instead of
    the menus. it_keyin also takes keys for windows asking VANILLAKEY; it_rawkey then converts the key with km_conv
    through the default keymap (KM_DEFKM): a press giving exactly one character sends VANILLAKEY with it as code,
    anything else is swallowed. PPShow (17 Bit disks) waits on VANILLAKEY | MOUSEBUTTONS with RMBTRAP.
  - Verifications (intuition-input-menus §2.5): it_verify(window, class, code) returns 1 when the window does not ask
    for the class; otherwise the message goes out under Forbid with IB_VPORT (PA_SIGNAL on the input task's event
    signal) as reply port and the input task waits there: result = the Code at the time of the reply, 4 without a
    message or when ModifyIDCMP removes the class (it_vcancel replies it with Code 4). MENUVERIFY: MENUHOT before a
    menu opens (MENUCANCEL: no menu, the release comes as MOUSEBUTTONS MENUUP through IB_RMBWIN) and before a
    keyboard shortcut (MENUCANCEL: MENUPICK MENUNULL), MENUWAITING to the screen's other MENUVERIFY windows one by
    one (mn_waiting), MOUSEBUTTONS MENUUP to all of them when a menu closes (mn_menuup). SIZEVERIFY before a resize
    (4 prevents it). DMRequest (it_dmreq, §3.12): the first right press only shows the bar (IB_DMRSTATE 1, no
    tracking); released within the double-click time it goes (state 2) and a second press within that time and
    10 x 5 pixels sends REQVERIFY then opens the requester (POINTREL from the mouse, kept inside the window);
    moving away or running out of time while held turns the bar into the menu (it_menumove, after MENUWAITING);
    released and expired (checked at ticks, keys and the next press, it_dmrtick) gives MENUPICK MENUNULL. While a
    verification waits, the pointer handler holds the movement back (IB_VPX/IB_VPY) and applies it afterwards;
    keys wait in the 32-slot input ring.
  - After each activation, it_newactive sends IECLASS_EVENT code 1 (IECODE_NEWACTIVE, ie_EventAddress = the window)
    down the input.device handler chain (IND_WRITEEVENT, quick). A window's message pool grows when its 4 messages
    are all in use: 56-byte messages chained by IM_SPECIALLINK from WDX_XMSG, freed by CloseWindow. wn_pending
    looks for an unreplied message of a class in both: only one INTUITICKS is in circulation (§2.6); MOUSEMOVE is
    no longer merged, one per processed movement whose delta (IB_DMX/IB_DMY, from IB_LASTPX/Y set when the input
    task starts) is not zero (§1.3, §2.4).
  - DELTAMOVE and key history: the feeder puts {Prev1DownCode/Qual, Prev2DownCode/Qual} of the previous presses
    below $60 in ie_X/ie_Y (fd_history); it_keyin carries that long through the input ring (IB_EVSZ 10). RAWKEY's
    IAddress points at its copy in the message (IM_KEYHIST, messages are 56 bytes), VANILLAKEY's IAddress is its
    value, and km_conv sees it (dead keys in VANILLAKEY). DELTAMOVE windows get the history (keys) or the movement's
    delta in IntuitionBase units (IB_DMX/IB_DMY, summed into an unread MOUSEMOVE) in MouseX/MouseY, else 0.
  - BOOL results (issue #21): DoubleClick, Request, SetDMRequest, GetScreenData and CloseScreen return TRUE as 1,
    the C value 1.3 returns (intuition-screens §7.3 probed WBenchToFront/Back: 1). Directory Opus 4 sign-extends
    the word returned by DoubleClick and keeps -1 for "first click", so a -1 TRUE never opened an entry.
  - BOOL results of layers.library (Upfront/Behind/Move/Size/MoveLayerInFrontOf, BeginUpdate, DeleteLayer) and of
    the graphics region functions (Or/Xor/ClearRectRegion, Or/And/XorRegionRegion): 1 for TRUE, as probed on 1.3
    (layers-v34 §1.1, black-box probe `tests/booltrue_probe.s`). The void AndRectRegion returns 0 like 1.3.
  - Cluedo (2026-11-03): LoadSeg ends a hunk implicitly when a CODE/DATA/BSS block follows another one with no
    HUNK_END (C:border); OpenWindow fills wd_IFont (offset 128) with the RastPort font; Seek also returns its result
    in D1 (C:Type reads the length there; not in a spec yet); td_fill clears TDU_CYLOK when it reads another track
    than the one asked, so the next try recalibrates (the game steps DF0 itself through CIA-B).
  - WinUAE suite fixes (2026-11-03, dos-v34-spec §4b, dos-boot-sequence.md): LoadSeg accepts up to 4096 hunks
    (was 64; Shanghai has 180) and ignores a HUNK_END that follows no CODE/DATA/BSS block (headbanger doubles it);
    the boot assigns C L S DEVS LIBS FONTS always exist, with lock 0 (= root of the boot volume, dos_resolve takes
    dn_Task) when the directory is missing, chained S L C FONTS DEVS LIBS SYS as on 1.3; the shell treats TAB as a
    separator; coldstart lights the power LED (CIA-A PRA bit 1 = 0) after ResModules, because Shanghai's intro
    compares the whole PRA byte with $BC.
  - pr_StackSize (issue #16, dos-v34-spec §4a): proc_create writes the stack size it is given, unrounded, so
    CreateProc and Workbench tools get the value they asked for; rt_createproc stores the BCPL size without our
    CP_STKEXTRA margin, because c:NewCLI passes its own pr_StackSize on to the CLI it creates. Directory Opus 4.12
    checks the pr_StackSize of the child it makes with CreateProc(...,16384) and refused to run while it read 0.
  - strap: the bootblock runs with the interrupts enabled (supervisor, IPL 0, previous SR restored after), and
    the strap returns the entry point the bootblock gives in A0. When it is dos.library's rt_Init, dos starts on
    DF0: as before; anything else is a game or demo loaded by its own bootblock, entered in supervisor at IPL 0
    (1.3 runs such code at IPL 3, never 7: oracle probe). Tintin on the Moon (custom bootblock, non-DOS disk)
    started AmigaDOS instead of its game; Spaceballs "State of the Art" and Tintin waited forever at IPL 7 on a
    counter or the blitter. `tests/bootblock_c.s` now returns the dos rt_Init like a standard bootblock.
  - trackdisk track cache: the multi-slot cache (8 slots then, 4 since 2026-11-06) only in fast memory (slow RAM included), otherwise 1 slot, so that a 512 KB
    chip-only A500 keeps its chip RAM for games (Bubble Bobble starts again; `docs/MEMORY-USAGE.md`).
    Debugging tool `tests/allocsnoop.s`: SetFunction spy of AllocMem on the serial port.
  - Tests (`tests/garea_probe.sh`): `execsched_test.s` (Debug waits for `r`/`g` on serial), `tdraw_test.s`,
    `kbdinp_test.s`, `res_test.s`; `dosexit_test.s` runs with `tests/dosexit_probe.sh`.

Menu-bar, item-box and submenu layers initialize their font and algorithmic style from the screen. A freshly
created layer's global graphics default can otherwise overflow menu items sized for a narrower screen font.
`tests/menufont.s` drives real right-button input and checks rendered widths using authored solid glyphs.

All proportional-gadget drawing, including the initial held-knob press, preserves the client RastPort's pens and
drawing mode. Restoration uses the public graphics setters so its per-plane minterms agree with those fields.
`tests/propstate.s` drives the real input path and verifies state and template replacement after a drag.

String-gadget background clearing is limited to complete visible text cells, the font height and the buffer's
padding capacity. Extra rows or partial columns in the declared gadget box are preserved: an application may
draw its border there. `tests/stringbounds.s` verifies these guards and clearing after text is shortened.

New ordinary window RastPorts inherit the screen's font rather than the graphics global default. `Window.IFont`
and the border RastPort of a GIMMEZEROZERO window use that screen font too; the GZZ inner RastPort keeps its newly
initialized global default, matching 1.3. `tests/windowfont.s` checks these distinct font states, and ordinary
window text advance and pixel guards around authored text.

Short Intuition windows retain their requested positive height, including a close-only 27×10 helper. A title
border or gadget taller than the window is clipped by its layer; it must not enlarge the window into the one
below. `tests/smallwindow.s` checks returned heights, layer bounds and sentinel pixels below the requested edge,
through the normal and quick Intuition test groups.

See `docs/PLAN.md` for what comes next and `docs/CLEANROOM.md` for the wall.
