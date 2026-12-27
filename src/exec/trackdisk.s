; src/exec/trackdisk.s — trackdisk.device: DF0-DF3 (Paula disk DMA, MFM, track cache, writing).
; RTF_AUTOINIT ROMTag (pri 20) -> AUTOINIT path of InitResident (MakeLibrary + Enqueue DeviceList). V34 quirk: data
; table sets LN_TYPE + LIB_VERSION, init func sets LN_NAME.
;
; Units: Open(unit 0-3) succeeds if a 3.5" DD drive is connected (DF0 always; DF1-3 from the identifier read by
; disk.resource at startup, HRM external-drive protocol), otherwise TDERR_BadDriveType; unit >= 4 -> IOERR_OPENFAIL
; (OpenDevice convention: io_Error != 0, io_Device = 0). io_Unit points to the unit's state in the device base
; (select line, motor, head position, change counter); io_Unit = 0 (internal callers that FindName the device
; instead of opening it) means DF0. Every BeginIO runs in the caller's task under the device semaphore: the drives
; share one controller (select lines, step/side, the DMA channel), so one access at a time. It runs on a stack of the
; device, not on the caller's: 1.3 hands the request to a unit task, so callers may have little stack left (issue #49). The decoded-track
; cache is shared by the units (key = unit << 8 | track).
;
; IMPLEMENTATION track ("clean"): AutoDocs trackdisk.device + exec + devices/trackdisk.i (public). NO ROM reading.

                include "exec.i"
                include "disk.i"

                xdef    td_read_track0
                xdef    td_read_track
                xdef    td_decode_track
                xdef    td_disk_present
                xdef    td_lowmem
                xref    exec_CopyMem
                xref    sem_obtain           ; semaphores.s

; --- trackdisk constants (devices/trackdisk.i) + exec io errors (io.i) ---
NUMUNITS       EQU 4                 ; DF0..DF3
IOERR_BADLENGTH EQU -4               ; io_Offset/io_Length not a multiple of the sector size (M6z)
TDERR_BadDriveType EQU 33            ; no Amiga 3.5" drive on this unit
DR_LVO_GETUNITID EQU -30             ; disk.resource GetUnitID(unit d0) -> d0 = DRT_AMIGA (0): 3.5" DD drive
TD_SEMSIZE     EQU 46                ; struct SignalSemaphore
; struct DiscResourceUnit (resources/disk.h) and the disk.resource / ciab.resource vectors used here
DRU_DISCBLOCK  EQU MN_SIZE
DRU_DISCSYNC   EQU MN_SIZE+IS_SIZE
DRU_INDEX      EQU MN_SIZE+2*IS_SIZE
DRU_SIZE       EQU MN_SIZE+3*IS_SIZE
DR_LVO_GETUNIT EQU -18
DR_LVO_GIVEUNIT EQU -24
DR_FLAGS       EQU LIB_SIZE+4        ; struct DiscResource: dr_Flags
DRB_ACTIVE     EQU 7                 ; a driver holds the controller
CIA_LVO_ABLEICR EQU -18
CIA_LVO_SETICR EQU -24
TD_LVO_CAUSE   EQU -180              ; exec Cause
SIGB_SINGLE    EQU 4
; commands run in the caller's context on 1.3, which never check the ETD change count (raw-changeint §1)
TD_IMMEDIATE   EQU $000C61C2
; commands that never write io_Actual
TD_KEEPACT     EQU (1<<TD_SEEK)|(1<<TD_FORMAT)|(1<<TD_REMOVE)|(1<<TD_RAWREAD)|(1<<TD_RAWWRITE)|(1<<TD_ADDCHANGEINT)|(1<<TD_REMCHANGEINT)
; per-unit state (device base + TDU_UNIT0 + unit * TDU_UNITSZ; io_Unit points to it)
TDU_KEY        EQU 0                 ; word: unit << 8 (high byte of the cache keys of this drive)
TDU_SEL        EQU 2                 ; byte: CIA-B PRB with this drive selected, everything else high (motor off)
TDU_MOTOR      EQU 3                 ; byte: motor on (latched): no spin-up at the next access
TDU_CYLOK      EQU 4                 ; byte: 0 = head position unknown (recalibrate); != 0 = TDU_CYL reliable
TDU_PRESENT    EQU 5                 ; byte: a 3.5" DD drive is connected
TDU_CYL        EQU 6                 ; word: current cylinder of the head
TDU_MCNT       EQU 8                 ; word: VBlank ticks before turning off the idle motor
TDU_CHG        EQU 10                ; long: disk change counter (TD_CHANGENUM): +1 per removal, +1 per insertion
TDU_ABSENT     EQU 16                ; byte: != 0 = no disk (last state seen on /CHNG); set at init, so the first
                                     ; poll that finds a disk counts one insertion (counter 1 after a boot)
TDU_REMINT     EQU 18                ; long: struct Interrupt of TD_REMOVE (0 = none)
TDU_CHGLIST    EQU 22                ; struct List: TD_ADDCHANGEINT requests (linked through their own node)
TDU_DRU        EQU 36                ; struct DiscResourceUnit: disk.resource ownership of the controller
TDU_UNITSZ     EQU TDU_DRU+DRU_SIZE
TDU_UNIT0      EQU LIB_SIZE          ; 34: unit 0 (the M6T proof checks io_Unit = base + 34)
TDB_SEM        EQU TDU_UNIT0+NUMUNITS*TDU_UNITSZ   ; SignalSemaphore: one drive access at a time
TD_SSNEST      EQU 14                              ; ss_NestCount
TD_SSQUEUE     EQU 44                              ; struct SignalSemaphore: ss_QueueCount (-1 = free)
TDB_DRES       EQU TDB_SEM+TD_SEMSIZE              ; disk.resource | 0
TDB_CIAB       EQU TDB_DRES+4                      ; ciab.resource | 0 (FLG index interrupt of INDEXSYNC)
TDB_IDXLEN     EQU TDB_CIAB+4                      ; word: DSKLEN value the index interrupt writes
TDB_IDXCNT     EQU TDB_IDXLEN+2                    ; byte: index pulses still to see before starting the DMA
TDB_HOLD       EQU TDB_IDXCNT+1                    ; byte: td_getunit nesting (controller held while > 0)
TDB_STK        EQU TDB_IDXCNT+2                    ; stack of BeginIO, used by the owner of TDB_SEM only
TDB_STKTOP     EQU TDB_STK+1024
TDBASE_SIZE    EQU TDB_STKTOP

; TD_NO_UNITCHECK=1 (RED): Open skips the unit number validation -> unit 4 (invalid) wrongly opens ->
; the "unit 4 fails" proof breaks -> "M6T TRACKDISK OK" absent. Isolates the unit validation. Default 0.
TD_NO_UNITCHECK EQU 0

; --- trackdisk.device ROMTag (scanned by build_reslist) ---
        EVEN
trackdisk_romtag:
        dc.w    RTC_MATCHWORD
        dc.l    trackdisk_romtag     ; RT_MATCHTAG = self
        dc.l    trackdisk_end        ; RT_ENDSKIP
        dc.b    RTF_AUTOINIT|RTF_COLDSTART,34,NT_DEVICE,20   ; RT_FLAGS, RT_VERSION, RT_TYPE, RT_PRI (20: trackdisk roadmap slot)
        dc.l    trackdisk_name       ; RT_NAME
        dc.l    trackdisk_name       ; RT_IDSTRING
        dc.l    trackdisk_inittab    ; RT_INIT -> AUTOINIT table
trackdisk_name:
        dc.b    "trackdisk.device",0
        EVEN
trackdisk_inittab:
        dc.l    TDBASE_SIZE          ; dataSize (Library + units + semaphore + stack)
        dc.l    trackdisk_vectors    ; funcTable
        dc.l    trackdisk_datatab    ; dataTable (InitStruct)
        dc.l    trackdisk_initfunc   ; initFunc
trackdisk_vectors:                   ; ABSOLUTE table, standard device order, terminated by -1
        dc.l    trackdisk_open       ; LVO -6
        dc.l    trackdisk_close      ; LVO -12
        dc.l    trackdisk_expunge    ; LVO -18
        dc.l    trackdisk_null       ; LVO -24 (reserved)
        dc.l    trackdisk_beginio    ; LVO -30
        dc.l    trackdisk_abortio    ; LVO -36
        dc.l    -1
trackdisk_datatab:
        dc.w    $E000,LN_TYPE,(NT_DEVICE<<8)  ; INITBYTE(LN_TYPE, NT_DEVICE)
        dc.w    $D000,LIB_VERSION,34          ; INITWORD(LIB_VERSION, 34)
        dc.b    0
        EVEN

; Open(device a6, iorequest a1, unit d0, flags d1): validates the unit number (DF0-3) and the drive. Success ->
; io_Unit = state of the unit, io_Device = base, io_Error = 0, OpenCnt++. Unit >= NUMUNITS or no drive -> failure
; (io_Error, io_Device = 0).
trackdisk_open:
                ifeq    TD_NO_UNITCHECK
        cmp.l   #NUMUNITS,d0
        bcc.s   .td_badunit          ; unit >= 4 (unsigned comparison) -> OpenDevice fails
                endc
        move.l  d0,d1                ; d1 = unit (flags no longer needed)
        mulu    #TDU_UNITSZ,d1
        lea     TDU_UNIT0(a6),a0
        add.l   d1,a0                ; a0 = &unit[unit]
                ifeq    TD_NO_UNITCHECK
        tst.b   TDU_PRESENT(a0)
        beq.s   .td_nodrive
                endc
        move.l  a0,IO_UNIT(a1)
        move.l  a6,IO_DEVICE(a1)     ; OpenDevice confirms the device in the request
        clr.b   IO_ERROR(a1)
        addq.w  #1,LIB_OPENCNT(a6)
        rts
.td_nodrive:
        move.b  #TDERR_BadDriveType,IO_ERROR(a1)
        clr.l   IO_DEVICE(a1)
        rts
.td_badunit:
        move.b  #IOERR_OPENFAIL,IO_ERROR(a1)
        clr.l   IO_DEVICE(a1)        ; io_Device = 0 -> OpenDevice failed (exec convention)
        rts

trackdisk_close:
        subq.w  #1,LIB_OPENCNT(a6)
        moveq   #0,d0
        rts
trackdisk_expunge:
        moveq   #0,d0                ; no expunge this milestone (resident base)
        rts
trackdisk_null:
        moveq   #0,d0
        rts

; BeginIO(device a6, iorequest a1): handles CMD_READ. Other commands -> IOERR_NOCMD. ReplyMsg if the request
; is NOT quick (B1 safeguard kept: otherwise DoIO waits forever). a6 = device base on entry/exit.
; M6z (prerequisite for D): MULTI-TRACK read. The byte offset is converted into (track, sector-in-track) via
; block = offset/512, track = block/11, sector = block%11; the loop reads each track touched (td_read_track +
; td_decode_track), copies up to the end of the track, and advances -> a request that CROSSES a track boundary
; is served in several reads (dos will read the filesystem beyond track 0). trackdisk contract: io_Offset
; and io_Length multiples of TD_SECTOR (512) -> IOERR_BADLENGTH guard otherwise; TD_DISKBYTES bound guard.
; LRU cache of TD_NCACHE decoded tracks (TD_CACHEBUF, allocated at the 1st CMD_READ; TD_NSLOW in A500 slow RAM, 1 without):
; a track only enters it if its 11 sectors have been decoded AND carry the requested number; flushed by /CHNG
; (td_check_change). The motor stays on between reads (td_motor_server turns it off after 2 s of inactivity).
; DEBT: a partially decoded track is not cached but its unreadable sectors return STALE
; bytes (no error) — "no bad-sector handling" debt; no impact on a clean disk.
;
; Stack: once the semaphore is held, everything runs on TDB_STK. Eon's bootblock calls DoIO with 128 bytes left; the
; caller's stack must also hold the 66-byte context of a task switch, so only two registers go there before
; sem_obtain. The semaphore is released under Forbid: no other task may enter TDB_STK before we have left it. A
; nested request stays on its caller's stack: a change interrupt, caused by a request, may send a command itself.
trackdisk_beginio:
        movem.l a1/a6,-(sp)
        lea     TDB_SEM(a6),a0
        move.l  ($4).w,a6            ; a6 = SysBase for the exec calls
        jsr     sem_obtain
        movem.l (sp)+,a0-a1          ; a0 = request, a1 = device base
        move.l  sp,d0
        cmp.w   #1,TDB_SEM+TD_SSNEST(a1)
        bne.s   .td_nested
        lea     TDB_STKTOP(a1),sp
.td_nested:
        move.l  d0,-(sp)
        movem.l d2-d7/a2-a5,-(sp)
        move.l  a0,a2                ; a2 = ioreq
        move.l  a1,a4                ; a4 = device base
        move.l  IO_UNIT(a2),d0
        bne.s   .td_unit
        lea     TDU_UNIT0(a4),a0
        move.l  a0,d0
.td_unit:
        move.l  d0,TD_CUNIT
        bsr     td_getunit           ; the drives are touched only while trackdisk holds the controller
        clr.b   IO_ERROR(a2)
        moveq   #0,d0                ; dispatch on the low byte; bit 15 = ETD variant (raw-changeint §1)
        move.b  IO_COMMAND+1(a2),d0
        cmp.w   #31,d0               ; commands that leave io_Actual alone (TD_FORMAT: spec trackdisk-write-v34 §8;
        bhi.s   .td_clract           ; seek, raw, remove and change interrupts: trackdisk-raw-changeint-v34)
        move.l  #TD_KEEPACT,d1
        btst    d0,d1
        bne.s   .td_nact
.td_clract:
        clr.l   IO_ACTUAL(a2)
.td_nact:
        tst.b   IO_COMMAND(a2)
        bpl.s   .td_std
        cmp.w   #31,d0               ; ETD: a queued command whose change count is older than the unit's -> 29
        bhi.s   .td_etd              ; (the immediate ones never check it)
        move.l  #TD_IMMEDIATE,d1
        btst    d0,d1
        bne.s   .td_std
.td_etd:
        bsr     td_check_change
        move.l  TD_CUNIT,a0
        move.l  TDU_CHG(a0),d1
        cmp.l   IOTD_COUNT(a2),d1
        bls.s   .td_etdok
        move.b  #TDERR_DiskChanged,IO_ERROR(a2)
        bra     .td_restore
.td_etdok:
        moveq   #0,d0
        move.b  IO_COMMAND+1(a2),d0
.td_std:
                ifeq    TD_READ_NOCMD
        cmp.w   #CMD_READ,d0
        beq.s   .td_read
                endc                 ; RED TD_READ_NOCMD: skips the recognition -> IOERR_NOCMD
        lea     td_cmdtab(pc),a0
.td_cmd:
        move.w  (a0)+,d1
        bmi.s   .td_nocmd
        move.w  (a0)+,d2
        cmp.w   d1,d0
        bne.s   .td_cmd
        lea     td_cmdtab(pc),a0
        jsr     0(a0,d2.w)           ; routine(a2 = request, a6 = SysBase)
        bra     .td_restore
.td_nocmd:
        move.b  #IOERR_NOCMD,IO_ERROR(a2)
        bra     .td_restore
.td_read:
        move.l  IO_OFFSET(a2),d3     ; d3 = current offset (bytes; advances per track)
        move.l  IO_LENGTH(a2),d2     ; d2 = remaining length (bytes)
        moveq   #0,d4               ; d4 = bytes transferred (accumulated io_Actual)
        ; alignment guard: offset AND length multiples of TD_SECTOR (512) — trackdisk contract
        move.l  d3,d0
        or.l    d2,d0
        and.l   #MFM_SECTSZ-1,d0
        beq.s   .td_aligned
        move.b  #IOERR_BADLENGTH,IO_ERROR(a2)
        bra     .td_restore
.td_aligned:
        ; bound guard: offset+length <= disk size
        move.l  d3,d0
        add.l   d2,d0
        cmp.l   #TD_DISKBYTES,d0
        bhi     .td_badrange
        bsr     td_check_change      ; disk changed/removed -> invalidates cache + head position
        bsr     td_require
        beq     .td_absent
        bsr     td_cachebuf          ; track cache, allocated at the first access
        beq     .td_nomem
        move.l  IO_DATA(a2),a5       ; a5 = destination (advances)
.td_bio_loop:
        tst.l   d2
        beq     .td_done_ok          ; nothing more to read -> success
        ; logical block -> (track, sector-in-track, byte-in-track)
        move.l  d3,d0
        lsr.l   #8,d0
        lsr.l   #1,d0                ; d0 = block = offset / 512  (< 1760)
        divu.w  #MFM_NSECT,d0        ; d0.w = track (quotient); high word = sector-in-track (remainder)
        move.l  d0,d1
        clr.w   d1
        swap    d1                   ; d1 = sector-in-track (0..10)
        and.l   #$FFFF,d0            ; d0 = track (0..159)
        lsl.l   #8,d1
        add.l   d1,d1                ; d1 = sector*512 = byte-in-track (lsl #9 forbidden on 68000)
        move.l  d1,d6                ; d6 = byte-in-track (preserved for the copy)
        move.l  #MFM_SECBUF,d5       ; n = min(remaining length, bytes up to the end of the track)
        sub.l   d6,d5                ; d5 = available up to the end of the track
        cmp.l   d2,d5
        bls.s   .td_n_ok
        move.l  d2,d5                ; otherwise n = remaining length
.td_n_ok:                           ; d5 = n (multiple of 512)
                ifne    TD_NOSEEK
        moveq   #0,d0               ; RED TD_NOSEEK: forces track 0 -> read succeeds, wrong contents
                endc
        move.l  TD_CUNIT,a0
        or.w    TDU_KEY(a0),d0       ; d0 = cache key of the track
        ; LRU cache of decoded tracks: each 512-byte OFS block used to reread a WHOLE track; and OFS keeps
        ; alternating between the directory track and the data tracks (measured: 222 reads for 58 tracks at the
        ; Workbench boot with a single track in cache). A cached track is served without disk access.
        bsr     td_cache_slot        ; d1 = slot number, a3 = its buffer; Z = found in cache
        beq.s   .td_cached
        bsr     td_fill              ; d0 = 0 complete track (cached), 1 partial, -1 unreadable
        move.l  a1,d7                ; d7 = read code if a requested sector is missing
        tst.l   d0
        bmi     .td_noread
        beq.s   .td_cached
        move.l  a0,d1                ; incomplete track: each requested sector must be part of it (never the
        move.l  d6,d0                ; stale contents of the buffer)
        lsr.l   #8,d0
        lsr.l   #1,d0                ; d0 = first requested sector
        move.l  d2,-(sp)
        move.l  d5,d2
        lsr.l   #8,d2
        lsr.l   #1,d2
        subq.l  #1,d2                ; d2 = requested sectors - 1
.td_pchk:
        btst    d0,d1
        beq.s   .td_pmiss
        addq.l  #1,d0
        dbra    d2,.td_pchk
        move.l  (sp)+,d2
        bra.s   .td_cached
.td_pmiss:
        move.l  (sp)+,d2
        bra     .td_noread
.td_cached:
        move.l  a3,a0                ; copy n bytes: src = sectorbuf + byte-in-track, dst = a5
        add.l   d6,a0
        move.l  a5,a1
        move.l  d5,d0
        jsr     exec_CopyMem
        move.l  a1,a5                ; dst += n
        add.l   d5,d3                ; offset += n
        add.l   d5,d4                ; actual += n
        sub.l   d5,d2                ; remaining length -= n
        bra     .td_bio_loop
.td_done_ok:
        move.l  d4,IO_ACTUAL(a2)     ; bytes transferred
        clr.b   IO_ERROR(a2)
        bra.s   .td_restore
.td_noread:
        move.l  d4,IO_ACTUAL(a2)     ; bytes transferred before the failure (0 if the 1st track fails)
        move.b  d7,IO_ERROR(a2)
        bra.s   .td_restore          ; sectorbuf = persistent cache: never freed
.td_badrange:
        move.b  #IOERR_BADLENGTH,IO_ERROR(a2) ; beyond the disk: same code as a misaligned request (write §5.2)
        bra.s   .td_restore
.td_absent:
        move.b  #TDERR_DiskChanged,IO_ERROR(a2) ; no floppy: 29 at once, without the motor
        bra.s   .td_restore
.td_nomem:
        move.b  #TDERR_NoMem,IO_ERROR(a2)
.td_restore:
        bsr     td_giveunit
        jsr     LVO_FORBID(a6)
        lea     TDB_SEM(a4),a0
        jsr     LVO_RELEASESEMAPHORE(a6)
        cmp.b   #TD_ADDCHANGEINT,IO_COMMAND+1(a2)
        bne.s   .td_reply
        tst.b   IO_ERROR(a2)
        beq.s   .td_bdone            ; installed change interrupt: only TD_REMCHANGEINT replies it
.td_reply:
        btst    #0,IO_FLAGS(a2)      ; IOF_QUICK (bit 0)?
        bne.s   .td_bdone
        move.l  a2,a1                ; not quick -> ReplyMsg(ioreq)
        jsr     LVO_REPLYMSG(a6)
.td_bdone:
        move.l  a4,a0
        movem.l (sp)+,d2-d7/a2-a5
        move.l  (sp),sp              ; the caller's stack
        move.l  a0,-(sp)
        jsr     LVO_PERMIT(a6)       ; a task waiting for the drive or for the reply may run now
        move.l  (sp)+,a6             ; restore a6 = device base
        rts
        even
trackdisk_abortio:
        moveq   #0,d0
        rts

; initFunc (D0=base, A0=segList, A6=ExecBase) -> D0 = base. Sets the name (V34 quirk). Units: select line, drive
; identifier from disk.resource (DF0 is always there), head position unknown (low memory and the base are not
; cleared on reset).
trackdisk_initfunc:
        clr.l   TD_CACHEBUF
        move.w  #1,TD_CNSLOTS
        bsr     td_cache_flush
        sf      TD_BUSY
        movem.l d0/d2/a1-a3,-(sp)
        move.l  d0,a2                ; a2 = base
        clr.l   TD_DMABUF
        bsr     td_dmabuf            ; taken now, while CHIP memory is free: a game that fills it keeps its reads
        move.l  a2,TD_BASEP
        lea     TDU_UNIT0(a2),a0
        move.l  a0,TD_CUNIT
        lea     TDB_SEM(a2),a0
        jsr     LVO_INITSEMAPHORE(a6)
        lea     td_drname(pc),a1
        jsr     LVO_OPENRESOURCE(a6)
        move.l  d0,a3                ; a3 = disk.resource | 0
        lea     TDU_UNIT0(a2),a1
        moveq   #0,d2                ; d2 = unit
.ti_unit:
        move.w  d2,d0
        lsl.w   #8,d0
        move.w  d0,TDU_KEY(a1)
        moveq   #CIAF_DSKSEL0,d0
        lsl.b   d2,d0
        not.b   d0
        move.b  d0,TDU_SEL(a1)
        sf      TDU_MOTOR(a1)
        sf      TDU_CYLOK(a1)
        clr.w   TDU_CYL(a1)
        clr.w   TDU_MCNT(a1)
        clr.l   TDU_CHG(a1)
        st      TDU_ABSENT(a1)
        clr.l   TDU_REMINT(a1)
        lea     TDU_CHGLIST(a1),a0
        move.l  a0,LH_TAILPRED(a0)
        clr.b   LH_TAILPRED+4(a0)    ; lh_Type
        addq.l  #LH_TAIL,a0
        clr.l   (a0)
        move.l  a0,-LH_TAIL(a0)
        lea     TDU_DRU(a1),a0       ; DiscResourceUnit: block interrupt = end of a DMA (relayed by disk.resource
        moveq   #DRU_SIZE/2-1,d0     ; while the unit holds the controller), index interrupt = start of an
                                     ; INDEXSYNC transfer, no sync interrupt
.ti_dru:
        clr.w   (a0)+
        dbra    d0,.ti_dru
        move.w  #DRU_SIZE,TDU_DRU+MN_LENGTH(a1)
        move.b  #NT_INTERRUPT,TDU_DRU+DRU_INDEX+LN_TYPE(a1)
        lea     trackdisk_name(pc),a0
        move.l  a0,TDU_DRU+DRU_INDEX+LN_NAME(a1)
        move.l  a2,TDU_DRU+DRU_INDEX+IS_DATA(a1)
        move.l  #td_index_int,TDU_DRU+DRU_INDEX+IS_CODE(a1)
        move.b  #NT_INTERRUPT,TDU_DRU+DRU_DISCBLOCK+LN_TYPE(a1)
        move.l  a0,TDU_DRU+DRU_DISCBLOCK+LN_NAME(a1)
        move.l  #td_dskblk_int,TDU_DRU+DRU_DISCBLOCK+IS_CODE(a1)
        tst.w   d2
        seq     TDU_PRESENT(a1)      ; DF0: no identification register, always present
        beq.s   .ti_next
        move.l  a3,d0
        beq.s   .ti_next
        movem.l a1/a6,-(sp)
        move.l  d2,d0
        move.l  a3,a6
        jsr     DR_LVO_GETUNITID(a6)
        movem.l (sp)+,a1/a6
        tst.l   d0                   ; DRT_AMIGA (DRT_EMPTY = $FFFFFFFF: no drive)
        seq     TDU_PRESENT(a1)
.ti_next:
        lea     TDU_UNITSZ(a1),a1
        addq.w  #1,d2
        cmp.w   #NUMUNITS,d2
        blo     .ti_unit
        move.l  a3,TDB_DRES(a2)
        lea     td_ciabname(pc),a1
        jsr     LVO_OPENRESOURCE(a6)
        move.l  d0,TDB_CIAB(a2)
        clr.b   TDB_IDXCNT(a2)
        clr.b   TDB_HOLD(a2)
        lea     TD_VBLINT,a1         ; VBlank server that turns off the idle motors
        clr.l   LN_SUCC(a1)
        clr.l   LN_PRED(a1)
        move.b  #NT_INTERRUPT,LN_TYPE(a1)
        clr.b   LN_PRI(a1)
        lea     trackdisk_name(pc),a0
        move.l  a0,LN_NAME(a1)
        move.l  a2,IS_DATA(a1)
        move.l  #td_motor_server,IS_CODE(a1)
        moveq   #INTB_VERTB,d0
        jsr     LVO_ADDINTSERVER(a6)
        movem.l (sp)+,d0/d2/a1-a3
        move.l  d0,a1
        lea     trackdisk_name(pc),a0
        move.l  a0,LN_NAME(a1)
        rts
td_drname:
        dc.b    "disk.resource",0
td_ciabname:
        dc.b    "ciab.resource",0
        even

; td_cache_flush(): empties all the cache slots (disk changed, init). Preserves everything.
td_cache_flush:
        movem.l d0/a0-a1,-(sp)
        lea     TD_CTRK,a0
        lea     TD_CDIRTY,a1
        moveq   #TD_NCACHE-1,d0
.cf_lp:
        move.w  #$FFFF,(a0)+
        sf      (a1)+
        dbra    d0,.cf_lp
        movem.l (sp)+,d0/a0-a1
        rts

; td_pinned(d1.w = slot) -> Z = 0 if it holds a modified track of a drive with no floppy: it waits for the file
; system's decision and cannot be reused. Preserves everything else.
td_pinned:
        movem.l d0/a0,-(sp)
        lea     TD_CDIRTY,a0
        tst.b   0(a0,d1.w)
        beq.s   .pn_ret
        move.w  d1,d0
        add.w   d0,d0
        lea     TD_CTRK,a0
        move.w  0(a0,d0.w),d0
        lsr.w   #8,d0                ; unit of the key
        mulu    #TDU_UNITSZ,d0
        move.l  TD_BASEP,a0
        lea     TDU_UNIT0(a0,d0.w),a0
        tst.b   TDU_ABSENT(a0)
.pn_ret:
        movem.l (sp)+,d0/a0          ; (movem keeps the flags)
        rts

; td_cache_slot(d0.w = track) -> d1.w = slot number, a3 = its buffer (TD_CACHEBUF + n*5632), Z = 1 if the track is
; there (hit); otherwise slot to fill: an empty one, failing that the least recently used that is not a modified
; track of an empty drive (td_pinned). Marks the access (LRU: TD_CAGE follows TD_CTRK). Clock overflow: ages reset
; to 0. Preserves d0/d2-d7/a0-a2/a4-a6.
td_cache_slot:
        movem.l d2-d5/a0,-(sp)
        addq.w  #1,TD_CTICK
        bne.s   .cs_tick
        lea     TD_CAGE,a0           ; clock wrapped to 0: restart from zero ages
        moveq   #TD_NCACHE-1,d1
.cs_clr:
        clr.w   (a0)+
        dbra    d1,.cs_clr
        move.w  #1,TD_CTICK
.cs_tick:
        move.w  TD_CNSLOTS,d2        ; d2 = number of slots
        lea     TD_CTRK,a0
        moveq   #0,d1
.cs_find:
        cmp.w   (a0)+,d0
        beq.s   .cs_hit
        addq.w  #1,d1
        cmp.w   d2,d1
        blo.s   .cs_find
        lea     TD_CTRK,a0           ; missing: first empty slot, otherwise the oldest
        moveq   #0,d1
        moveq   #0,d3                ; d3 = victim
        move.w  #$FFFF,d4            ; d4 = age of the victim
.cs_vict:
        cmp.w   #$FFFF,(a0)
        beq.s   .cs_miss             ; empty: d1
        bsr     td_pinned
        bne.s   .cs_vnext
        move.w  TD_CAGE-TD_CTRK(a0),d5
        cmp.w   d4,d5
        bhs.s   .cs_vnext
        move.w  d5,d4
        move.w  d1,d3
.cs_vnext:
        addq.l  #2,a0
        addq.w  #1,d1
        cmp.w   d2,d1
        blo.s   .cs_vict
        move.w  d3,d1
.cs_miss:
        moveq   #1,d5                ; Z = 0: to be read
        bra.s   .cs_mark
.cs_hit:
        moveq   #0,d5                ; Z = 1: in cache
.cs_mark:
        move.w  d1,d3
        add.w   d3,d3
        lea     TD_CAGE,a0
        move.w  TD_CTICK,0(a0,d3.w)
        moveq   #0,d3
        move.w  d1,d3
        mulu    #MFM_SECBUF,d3
        move.l  TD_CACHEBUF,a3
        add.l   d3,a3
        tst.l   d5
        movem.l (sp)+,d2-d5/a0       ; movem does not touch the CCR
        rts

; td_cache_drop(): empties the cache slots of the current unit, modified tracks included (CMD_CLEAR).
; td_cache_forget(): the same for the unmodified tracks only (disk changed): a modified track waits for the file
; system, which writes it once the disk is back (Retry of its "You MUST replace volume" requester) or drops it with
; CMD_CLEAR. Preserve everything.
td_cache_forget:
        movem.l d0-d2/a0-a1,-(sp)
        moveq   #0,d2                ; d2 = 0: the modified tracks stay
        bra.s   td_cache_unit
td_cache_drop:
        movem.l d0-d2/a0-a1,-(sp)
        moveq   #-1,d2
td_cache_unit:
        move.l  TD_CUNIT,a0
        move.b  TDU_KEY(a0),d1       ; high byte of the keys = unit
        lea     TD_CTRK,a0
        lea     TD_CDIRTY,a1
        moveq   #TD_NCACHE-1,d0
.cd_lp:
        cmp.b   (a0),d1
        bne.s   .cd_nx
        tst.b   (a1)
        beq.s   .cd_drop
        tst.l   d2
        beq.s   .cd_nx
.cd_drop:
        move.w  #$FFFF,(a0)
        sf      (a1)
.cd_nx:
        addq.l  #2,a0
        addq.l  #1,a1
        dbra    d0,.cd_lp
        movem.l (sp)+,d0-d2/a0-a1
        rts

; td_motor_server (VERTB server, a1 = device base): turns off each motor after TD_MOTORIDLE ticks without access (1.3's
; trackdisk has no such timer: its file system sends TD_MOTOR 0, raw-changeint §13; ours only does after a write-back).
; Ignored during an access (TD_BUSY) and while any driver holds the controller through disk.resource (another
; program's DMA would stop with its motor). Turn-off = selection with the motor bit high (latch off) then
; deselection. -> d0 = 0 (Z: the chain continues).
td_motor_server:
        move.l  a1,-(sp)
        tst.l   TD_DMATASK           ; DMA awaited by a task: delay counted down, at zero it is woken up
        beq.s   .ms_motor
        subq.w  #1,TD_DMATMO
        bgt.s   .ms_motor
        clr.w   TD_DMATMO
        move.l  TD_DMATASK,a1
        moveq   #SIGF_SINGLE,d0
        jsr     LVO_SIGNAL(a6)
.ms_motor:
        move.l  (sp)+,a0
        tst.b   TD_BUSY
        bne.s   .ms_ret
        move.l  TDB_DRES(a0),d0
        beq.s   .ms_units
        move.l  d0,a1
        btst    #DRB_ACTIVE,DR_FLAGS(a1)
        bne.s   .ms_ret
.ms_units:
        lea     TDU_UNIT0(a0),a0
        moveq   #NUMUNITS-1,d1
.ms_unit:
        tst.b   TDU_MOTOR(a0)
        beq.s   .ms_next
        subq.w  #1,TDU_MCNT(a0)
        bgt.s   .ms_next
        bsr.s   td_motor_off
.ms_next:
        lea     TDU_UNITSZ(a0),a0
        dbra    d1,.ms_unit
.ms_ret:
        moveq   #0,d0
        rts
; td_motor_off(a0 = unit): motor latched off, drive deselected. Preserves everything.
td_motor_off:
        move.b  #PRB_OFF,CIAB_PRB
        move.b  TDU_SEL(a0),CIAB_PRB
        move.b  #PRB_OFF,CIAB_PRB
        sf      TDU_MOTOR(a0)
        rts

; td_select(a0 = unit): selects the drive, re-latching its current motor state -> d0.b = PRB value written. The
; caller deselects with d0 | PRB_DESEL (motor bit kept). Clobbers d0.
PRB_DESEL       EQU $78              ; the four select lines
td_select:
        move.b  TDU_SEL(a0),d0
        tst.b   TDU_MOTOR(a0)
        beq.s   .sl_off
        and.b   #PRB_MOTOR_ON,d0
        move.b  #PRB_MOTOR_ON,CIAB_PRB
        move.b  d0,CIAB_PRB
        rts
.sl_off:
        move.b  #PRB_OFF,CIAB_PRB
        move.b  d0,CIAB_PRB
        rts

; td_check_change(a6 = SysBase): selects the current drive (motor state kept) and reads /CHNG (low = disk
; removed/changed since the last head step; only a step with a disk present releases it). Low -> invalidates the
; unit's cached tracks AND its head position (recalibration). A transition of the unit's disk state is a change:
; removal (low while a disk was there) or insertion (high while none was), counted in TD_CHANGENUM, then the
; TD_REMOVE interrupt and the TD_ADDCHANGEINT interrupts are Cause()d (spec trackdisk-raw-changeint-v34 §5.4, §6.2).
; Clobbers d0. Cost: 3 PRB writes, no spin-up.
td_check_change:
        movem.l d1/a0-a1,-(sp)
        move.l  TD_CUNIT,a0
        st      TD_BUSY
        move.b  #$FF,CIAB_DDRB
        bsr.s   td_select
        btst    #DSKB_CHANGE,CIAA_PRA_HW
        sne     d1                   ; d1 = $FF if /CHNG high (no change)
        or.b    #PRB_DESEL,d0
        move.b  d0,CIAB_PRB
        sf      TD_BUSY
        tst.b   d1
        bne.s   .cc_high
        bsr     td_cache_forget
        sf      TDU_CYLOK(a0)
        tst.b   TDU_ABSENT(a0)
        bne.s   .cc_ret              ; still no disk
        st      TDU_ABSENT(a0)       ; removal
        bra.s   .cc_event
.cc_high:
        tst.b   TDU_ABSENT(a0)
        beq.s   .cc_ret
        sf      TDU_ABSENT(a0)       ; insertion (unmodified tracks were dropped when /CHNG was seen low)
.cc_event:
        addq.l  #1,TDU_CHG(a0)
        bsr.s   td_signal_change
.cc_ret:
        movem.l (sp)+,d1/a0-a1
        rts

; td_signal_change(a0 = unit, a6 = SysBase): Cause() of the TD_REMOVE interrupt, then of the interrupt (io_Data) of
; every TD_ADDCHANGEINT request, in installation order. Preserves everything.
td_signal_change:
        movem.l d0-d1/a0-a2,-(sp)
        move.l  a0,a2
        move.l  TDU_REMINT(a2),d0
        beq.s   .sg_list
        move.l  d0,a1
        jsr     TD_LVO_CAUSE(a6)
.sg_list:
        move.l  TDU_CHGLIST(a2),a2   ; lh_Head
.sg_lp:
        tst.l   (a2)                 ; ln_Succ = 0: list tail
        beq.s   .sg_ret
        move.l  IO_DATA(a2),d0
        beq.s   .sg_nx
        move.l  d0,a1
        jsr     TD_LVO_CAUSE(a6)
.sg_nx:
        move.l  (a2),a2
        bra.s   .sg_lp
.sg_ret:
        movem.l (sp)+,d0-d1/a0-a2
        rts

; td_dmabuf(a6 = SysBase) -> d0 = the CHIP buffer of the disk DMA (TD_DMASIZE bytes), allocated once and kept (1.3
; keeps its track buffer too); Z = 1 if there is no CHIP memory for it. Preserves d1-d7/a0-a6.
td_dmabuf:
        move.l  TD_DMABUF,d0
        bne.s   .db_ret
        movem.l d1/a0-a1,-(sp)
        move.l  #TD_DMASIZE,d0
        moveq   #MEMF_CHIP,d1
        jsr     LVO_ALLOCMEM(a6)
        move.l  d0,TD_DMABUF
        movem.l (sp)+,d1/a0-a1
.db_ret:
        tst.l   d0
        rts

; td_read_track0(a6=SysBase) -> d0 = TD_DMABUF holding the raw MFM track | 0 (timeout / no disk), on the current unit
; (TD_CUNIT; DF0 for the boot probes, which run before multitasking). MINIMAL B2:
; DDRB=$FF (suspect no. 1: without it PRB drives nothing); motor-on + select the drive (motor latch via SELx edge);
; spin-up (busy-loop + DSKRDY poll with timeout, continues); seek (recalibration cyl 0 + step-in + side);
; WORDSYNC DMA of one track; INTREQR DSKBLK poll with timeout (never hangs).
; Writes ONLY CIA-B PRB/DDRB (ports) -> the CIA-B timers (MICROHZ/M7a unit) are not touched.
; B2b: td_read_track(d0 = track number) seeks to the track first; td_read_track0 = reads track 0 (wrapper for
; the existing callers: M6U/M6V, BeginIO). track = cylinder*2 + side. CYLINDER-TRACKING: we follow TDU_CYL and
; step the DELTA towards the target (recalibration to 0 only if TDU_CYLOK==0) -> correct AND fast (cf. td_seek).
td_read_track0:
        moveq   #0,d0                 ; track 0
td_read_track:
        movem.l d2/d3/d6/a2,-(sp)
        move.l  d0,d6                 ; d6 = target track
        bsr     td_dmabuf             ; raw track buffer in chip RAM (DMA reads ONLY chip)
        beq     .rd_ret               ; no chip -> 0
        move.l  d0,a2                 ; a2 = buffer
        bsr     td_getunit            ; the controller, through disk.resource (DSKBLK comes to its owner)
        bsr     td_position           ; motor, selection, seek, side (IRQs restored)
.rd_dma:
        move.w  #INTF_DSKBLK,INTREQ   ; clear pending DSKBLK
        move.w  #$7F00,ADKCON         ; clear the disk bits 8-14 only: bits 0-7 belong to audio.device
                ifeq    TD_NO_DMA
        ; $9500 = SETCLR|MFMPREC|FAST|WORDSYNC. The FAST bit (rate 2 us/bit, standard DD) is the WinUAE FIX:
        ; without it (old $8400, FAST=0 = 4 us/bit) Paula samples the stream at the WRONG rhythm -> the bytes
        ; assemble (DSKBYT) but the bitstream is garbage -> $4489 never forms -> WORDEQUAL never ->
        ; read failed (proven stage=$53 on WinUAE). Lax FS-UAE decoded anyway. $9500 = official KS1.3
        ; read mode ($9100 = SETCLR|MFMPREC|FAST) + WORDSYNC. Cf. docs/analysis/trackdisk-official-timing.md.
        move.w  #(ADKF_SETCLR|ADKF_MFMPREC|ADKF_FAST|ADKF_WORDSYNC),ADKCON   ; $9500
        move.w  #TD_SYNC,DSKSYNC      ; $4489
        move.l  a2,DSKPT             ; DMA pointer = buffer (longword)
        move.w  #$4000,DSKLEN        ; reset/disable (quirk before arming)
        move.w  #(DMAF_SETCLR|DMAF_DISK),DMACON  ; DSKEN is already on since disk.resource init: re-set only in
                                     ; case a program cleared it (the master bit is left to its owner)
        move.w  #($8000|TD_RAWWORDS),DSKLEN   ; arms the read (DMAEN|len)
        move.w  #($8000|TD_RAWWORDS),DSKLEN   ; write 2x to start (hardware quirk)
                endc                 ; RED TD_NO_DMA: DMA not armed -> buffer stays at 0 -> no sync
        bsr     td_dmawait           ; end of DMA, or delay exceeded (no disk)
        bne.s   .rd_done
        bsr.s   .rd_stop             ; timeout -> 0
        moveq   #0,d0
        bra.s   .rd_give
.rd_done:
        bsr.s   .rd_stop
        move.l  a2,d0                ; d0 = buffer (success)
.rd_give:
        bsr     td_giveunit
.rd_ret:
        movem.l (sp)+,d2/d3/d6/a2
        rts
.rd_stop:
        move.w  #$4000,DSKLEN        ; disarm the disk DMA (DSKEN stays on, as on 1.3: custom-chips-v34 §3.1)
        move.w  #INTF_DSKBLK,INTREQ  ; clear DSKBLK
        move.w  #ADKF_WORDSYNC,ADKCON ; WORDSYNC off again: the raw commands read from an arbitrary bit phase
        move.b  #PRB_MOTOR_ON,CIAB_PRB ; deselect, motor left on (latched): the next read avoids the spin-up
        move.l  TD_CUNIT,a0
        move.w  #TD_MOTORIDLE,TDU_MCNT(a0) ; the VBlank server will turn it off after TD_MOTORIDLE idle ticks
        sf      TD_BUSY
        rts
; td_dmawait(a6 = SysBase; disk DMA armed) -> Z = 0 at the end of the DMA (DSKBLK), Z = 1 if it did not come in time.
; Multitasking running: DSKBLK is unmasked and the task waits for SIGF_SINGLE (td_dskblk_int, or the VBlank server
; after TD_DMATICKS frames): the processor stays available to the other tasks during the disk revolution, like 1.3;
; before that (boot, strap), INTREQR is polled in a loop. Preserves everything except the CCR.
TD_DMATICKS     EQU 50                ; 1 s: a track needs at most two revolutions (400 ms)
SIGF_SINGLE     EQU $10
td_dmawait:
        move.l  d0,-(sp)
        moveq   #TD_DMATICKS,d0
        bsr.s   td_dmawaitn
        movem.l (sp)+,d0             ; (movem does not touch the CCR)
        rts
; td_dmawaitn(d0.w = delay in frames): same as td_dmawait with another delay.
td_dmawaitn:
        movem.l d0-d2/a0-a1,-(sp)
        move.w  d0,d2
        tst.b   SCHED_ON
        beq.s   .dw_poll
        tst.l   EB_THISTASK(a6)
        beq.s   .dw_poll
        moveq   #0,d0
        moveq   #SIGF_SINGLE,d1
        jsr     LVO_SETSIGNAL(a6)    ; a leftover SIGF_SINGLE must not wake the wait
        sf      TD_DMADONE
        move.w  d2,TD_DMATMO
        move.l  EB_THISTASK(a6),TD_DMATASK
        move.w  #(INTF_SETCLR|INTF_DSKBLK),INTENA   ; (already finished: the interrupt fires at once)
.dw_wait:
        tst.b   TD_DMADONE
        bne.s   .dw_end
        tst.w   TD_DMATMO
        beq.s   .dw_end
        moveq   #SIGF_SINGLE,d0
        jsr     LVO_WAIT(a6)
        bra.s   .dw_wait
.dw_end:
        move.w  #INTF_DSKBLK,INTENA
        clr.l   TD_DMATASK
        tst.b   TD_DMADONE           ; Z = 1: delay exceeded
        bra.s   .dw_ret
.dw_poll:
        move.l  #$00080000,d2        ; without a disk, the DMA never finishes: bound
.dw_lp:
        move.w  INTREQR,d0
        btst    #1,d0                ; DSKBLK
        bne.s   .dw_ret              ; Z = 0
        subq.l  #1,d2
        bne.s   .dw_lp               ; Z = 1 on exit
.dw_ret:
        movem.l (sp)+,d0-d2/a0-a1    ; (movem does not touch the CCR)
        rts

; td_dskblk_int: dru_DiscBlock of every unit, called by disk.resource's DSKBLK relay (level 1, a6 = SysBase) while
; trackdisk holds the controller: end of disk DMA -> masked, acknowledged, the waiting task is woken up. The DSKBLK
; vector itself stays disk.resource's, so a program that takes the controller with GetUnit gets its own DMA end.
td_dskblk_int:
        move.w  #INTF_DSKBLK,INTENA
        move.w  #INTF_DSKBLK,INTREQ
        st      TD_DMADONE
        move.l  TD_DMATASK,d0
        beq.s   .di_ret
        move.l  d0,a1
        moveq   #SIGF_SINGLE,d0
        jsr     LVO_SIGNAL(a6)
.di_ret:
        rts

; td_motor_on(a6 = SysBase): motor on (spin-up if needed), current drive (TD_CUNIT) selected -> a0 = unit, d1 = PRB
; value (drive selected, motor on, side 0, direction out, no step). TD_BUSY set (cleared by the caller at the end of
; its access). Clobbers d0/d2.
td_motor_on:
        st      TD_BUSY               ; the VBlank server no longer touches the drive
        move.l  TD_CUNIT,a0           ; a0 = unit
        move.b  TDU_SEL(a0),d1
        and.b   #PRB_MOTOR_ON,d1      ; d1 = PRB: drive selected, motor on, side 0, direction out, no step
        move.w  #INTF_DSKBLK,INTENA   ; makes sure DSKBLK is MASKED (we poll INTREQR, no spurious INT1 IRQ)
        move.b  #$FF,CIAB_DDRB        ; port B = OUTPUTS before writing PRB
        move.b  #PRB_MOTOR_ON,CIAB_PRB ; motor on (intention), everything deselected
        move.b  d1,CIAB_PRB           ; select the drive -> the SELx edge latches motor=on
        tst.b   TDU_MOTOR(a0)         ; motor left on since the previous read: already at speed
        bne.s   .mo_ready
        st      TDU_MOTOR(a0)
        move.l  #$00040000,d2         ; spin-up: busy-loop + DSKRDY poll (timeout = drive absent/empty)
.rd_spin:
        btst    #DSKB_RDY,CIAA_PRA_HW ; DSKRDY = 0 when ready
        beq.s   .mo_ready
        subq.l  #1,d2
        bne.s   .rd_spin
        ; DSKRDY not asserted within the spin-up window. CORRECTION (real-A500 debt lifted): on a real A500 /
        ; timing-exact WinUAE, /RDY is SLOW or NEVER asserts in this window while the disk IS SPINNING
        ; -> the old hard gate "motor off + return 0" rejected EVERY valid disk (all reads failed under
        ; timing-exact WinUAE, proven stage=2). We NO LONGER FAIL here: the loop has already allowed ~0.5-1 s of motor
        ; spin-up; we CONTINUE to the seek+DMA, where the DMA's WORDSYNC sync is the REAL presence test (the
        ; pre-B2 behaviour). Without a disk -> no sync -> DMA timeout further down -> returns 0 (slower than
        ; the old "no disk" probe but CORRECT). /RDY remains the FAST path via the "beq.s .mo_ready" above.
.mo_ready:
        rts

; td_position(d6 = track, a6 = SysBase): td_motor_on, then td_seek. -> d0 = 0 | TDERR_SeekError. Clobbers d1-d3/a0.
td_position:
        bsr     td_motor_on
; td_seek(d1 = PRB value of the selected drive, motor bit as wanted; d6 = track; a0 = unit; a6 = SysBase): head
; brought to the cylinder (cylinder tracking, recalibration if position unknown), side chosen; the motor latch is not
; changed. -> d0 = 0, or TDERR_SeekError if a recalibration did not find track 0 (the head is then assumed on
; cylinder 0 anyway, as before). Clobbers d2/d3.
td_seek:
        clr.w   -(sp)                 ; result
        ; CRITICAL SECTIONS of the seek: the step pulses write CIAB_PRB, and the MICROHZ source (CIA-B
        ; timer A, INT6) shares the SAME chip. An INT6 IRQ landing between the PRB writes of a step corrupts the
        ; head positioning -> the next read falls over (hang observed on a big seek towards a high
        ; block, e.g. "flt-intro" on the Lemmings disk; invisible as long as the boot only reads low blocks).
        ; Proven by bisection: a pure inter-step DELAY does NOT fix it (so not a settle defect), masking
        ; the IRQs DOES (3/3). Only each pulse (about 0.3 ms) and the side selection are masked: the 3 ms
        ; between steps and the 18 ms of settling stay interruptible. Masking the whole seek held the VBlank
        ; past the start of the picture (21 ms for one cylinder): a game that rewrites its bitplane pointers in
        ; its own level-3 handler (Caesar's title while it loads) showed garbled frames.
        ; --- seek to track d6 with CYLINDER TRACKING ---
        ; We remember the current cylinder (TDU_CYL, reliable iff TDU_CYLOK) and step the DELTA towards the target
        ; (IN if deeper, OUT if closer to 0) instead of recalibrating to zero on EVERY read. Recalibration
        ; (step OUT until DSKTRACK0, cap 85) ONLY if the position is unknown. CLEANLY fixes bug C
        ; (reading track 0 after a seek read the wrong track): the delta brings the head back to the right cylinder
        ; whatever its position. Much faster (not 85 steps per read) -> unblocks the floppy boot under
        ; the scheduler. Side-select independent of the cylinder. Real-A500 DEBT: no invalidation on disk-change
        ; (position assumed persistent; OK under FS-UAE, to revisit for a real eject/swap + periodic recal).
        move.w  d6,d3               ; d3 = target cylinder = track / 2
        lsr.w   #1,d3
                ifne    TD_NO_CYLTRACK
        sf      TDU_CYLOK(a0)       ; RED: forces recalibration on EVERY read (old slow behaviour)
                endc
        tst.b   TDU_CYLOK(a0)       ; position known?
        bne.s   .rd_known
        move.w  #85,d2              ; recalibration: step OUT until DSKTRACK0 (cap 85)
.rd_recal:
        btst    #DSKB_TRACK0,CIAA_PRA_HW
        beq.s   .rd_recdone
        bsr     .rd_step_out        ; one OUT step (widened pulse: strict drive / real A500 compatible)
        bsr     .rd_stepwait
        dbra    d2,.rd_recal
.rd_recdone:
        btst    #DSKB_TRACK0,CIAA_PRA_HW
        beq.s   .rd_rcok
        move.w  #TDERR_SeekError,(sp)
.rd_rcok:
        bsr     .rd_settle
        clr.w   TDU_CYL(a0)         ; known position = cylinder 0
        st      TDU_CYLOK(a0)
.rd_known:
                ifeq    SEEK_NOSTEP
        move.w  TDU_CYL(a0),d2
        sub.w   d3,d2               ; d2 = current - target
        beq.s   .rd_side            ; already on the right cylinder
        bmi.s   .rd_stepin          ; current < target -> step IN
.rd_stepout:                        ; current > target -> step OUT (towards 0) d2 times
        bsr     .rd_step_out        ; one OUT step (widened pulse)
        bsr     .rd_stepwait
        subq.w  #1,d2
        bne.s   .rd_stepout
        bra.s   .rd_seekdone
.rd_stepin:
        neg.w   d2                  ; |delta|
.rd_stepin_l:
        bsr     .rd_step_in         ; one IN step (widened pulse)
        bsr     .rd_stepwait
        subq.w  #1,d2
        bne.s   .rd_stepin_l
.rd_seekdone:
        bsr     .rd_settle          ; head settling ONCE, after the last step
        move.w  d3,TDU_CYL(a0)      ; position = target
                endc                ; RED SEEK_NOSTEP: no step (nor TDU_CYL update) -> stays in place
.rd_side:
        jsr     LVO_DISABLE(a6)
        move.b  d1,CIAB_PRB         ; side 0 (DSKSIDE=1, bit2=1; even track)
        btst    #0,d6
        beq.s   .rd_pend
        move.b  d1,d0
        and.b   #~CIAF_DSKSIDE,d0
        move.b  d0,CIAB_PRB         ; side 1 (DSKSIDE=0, bit2=0; odd track)
.rd_pend:
        jsr     LVO_ENABLE(a6)
        moveq   #0,d0
        move.w  (sp)+,d0
        rts
; Head delays (subq/bne loops ~= 2.54 us per iteration at 7.09 MHz): 3 ms between two steps (step rate of a DD
; drive) and 18 ms of settling ONCE after the last step. Before: ~83 ms after EACH step (3.3 s for 40 cyl).
; Counter in d0: preserves d1 (PRB value), d2 (step counter) AND d3 (target cylinder of the cylinder-tracking).
TD_STEPWAIT   EQU 1180              ; 3 ms
TD_SETTLE     EQU 7090              ; 18 ms
.rd_stepwait:
        move.l  #TD_STEPWAIT,d0
        bra.s   .rd_sloop
.rd_settle:
        move.l  #TD_SETTLE,d0
.rd_sloop:
        subq.l  #1,d0
        bne.s   .rd_sloop
        rts

; One step with a WIDENED PULSE (STRICT drive / real A500 compatibility). WinUAE's cycle-exact floppy model IGNORES
; a too-short /STEP (3 back-to-back CIAB_PRB writes = ~1.4 us low): the head does not move -> no valid track
; under the head -> no $4489 sync (proven: all reads stage=3/$53, forced recal ineffective). We
; set the DIRECTION, let it settle, then hold /STEP low for TD_STEP_DLY before releasing -> each
; step is received. d1 = PRB value of the selected drive (direction out, /STEP high). Clobbers d0; preserves d1,
; d2 (step counter) and d3 (target cylinder). FS-UAE unchanged (same edge).
TD_STEP_DLY   EQU $40               ; ~160 us wide (well above the drive minimum; << settle 82 ms)
.rd_step_out:
        jsr     LVO_DISABLE(a6)      ; the pulse's PRB writes are one critical section (a6 = SysBase)
        move.b  d1,CIAB_PRB         ; direc OUT (bit1=1), step=1: sets the direction
        bsr.s   .rd_stepdly         ; setup: direction stable before the step edge
        move.b  d1,d0
        subq.b  #CIAF_DSKSTEP,d0
        move.b  d0,CIAB_PRB         ; step=0: falling edge = the step
        bsr.s   .rd_stepdly         ; holds /STEP low (pulse width)
        move.b  d1,CIAB_PRB         ; step=1: release
        jmp     LVO_ENABLE(a6)
.rd_step_in:
        jsr     LVO_DISABLE(a6)
        move.b  d1,d0
        subq.b  #CIAF_DSKDIREC,d0
        move.b  d0,CIAB_PRB         ; direc IN (bit1=0), step=1
        bsr.s   .rd_stepdly
        move.b  d1,d0
        subq.b  #CIAF_DSKDIREC|CIAF_DSKSTEP,d0
        move.b  d0,CIAB_PRB         ; step=0: the step
        bsr.s   .rd_stepdly
        move.b  d1,d0
        subq.b  #CIAF_DSKDIREC,d0
        move.b  d0,CIAB_PRB         ; step=1
        jmp     LVO_ENABLE(a6)
.rd_stepdly:
        move.l  #TD_STEP_DLY,d0
.rd_sdloop:
        subq.l  #1,d0
        bne.s   .rd_sdloop
        rts

; table of the commands other than CMD_READ: (command, routine - td_cmdtab)
TDCMD           MACRO
        dc.w    \1,\2-td_cmdtab
                ENDM
td_cmdtab:
        TDCMD   CMD_WRITE,td_cmd_write
        TDCMD   TD_FORMAT,td_cmd_format
        TDCMD   CMD_UPDATE,td_cmd_update
        TDCMD   CMD_CLEAR,td_cmd_clear
        TDCMD   TD_MOTOR,td_cmd_motor
        TDCMD   TD_PROTSTATUS,td_cmd_prot
        TDCMD   TD_CHANGENUM,td_cmd_chgnum
        TDCMD   TD_CHANGESTATE,td_cmd_chgstate
        TDCMD   TD_GETNUMTRACKS,td_cmd_ntracks
        TDCMD   TD_GETDRIVETYPE,td_cmd_drivetype
        TDCMD   TD_SEEK,td_cmd_seek
        TDCMD   TD_RAWREAD,td_cmd_rawread
        TDCMD   TD_RAWWRITE,td_cmd_rawwrite
        TDCMD   TD_REMOVE,td_cmd_remove
        TDCMD   TD_ADDCHANGEINT,td_cmd_addchg
        TDCMD   TD_REMCHANGEINT,td_cmd_remchg
        dc.w    -1                   ; CMD_RESET/STOP/START/FLUSH included: IOERR_NOCMD, no effect (spec §8)

td_cmd_drivetype:
        move.l  #DRIVE3_5,IO_ACTUAL(a2)
        rts
; TD_REMOVE: io_Data = the unit's single remove interrupt (0 clears it), replacing the previous one.
td_cmd_remove:
        move.l  TD_CUNIT,a0
        move.l  IO_DATA(a2),TDU_REMINT(a0)
        rts
; TD_ADDCHANGEINT: the request itself joins the unit's change list and stays in use (never replied while installed;
; IOF_QUICK cleared, so DoIO would wait for ever, as on 1.3); its io_Data is Cause()d at each disk change.
td_cmd_addchg:
        move.l  TD_CUNIT,a0
        lea     TDU_CHGLIST(a0),a0
        move.l  a2,a1
        jsr     LVO_ADDTAIL(a6)
        move.b  #NT_MESSAGE,LN_TYPE(a2)
        bclr    #0,IO_FLAGS(a2)
        rts
; TD_REMCHANGEINT: the request (the one given to TD_ADDCHANGEINT) leaves the list it is on; replied normally.
td_cmd_remchg:
        move.l  a2,a1
        jmp     LVO_REMOVE(a6)

; TD_SEEK: io_Offset = byte offset (multiple of 512, up to the disk size INCLUDED: 901120 seeks to track 160);
; head moved to its track, motor latch untouched. A failed recalibration is not reported (spec §3).
td_cmd_seek:
        move.l  IO_OFFSET(a2),d0
        move.l  d0,d1
        and.l   #MFM_SECTSZ-1,d1
        bne.s   .sk_bad
        cmp.l   #TD_DISKBYTES,d0
        bhi.s   .sk_bad
        lsr.l   #8,d0
        lsr.l   #1,d0
        divu    #MFM_NSECT,d0
        moveq   #0,d6
        move.w  d0,d6                ; d6 = track (0..160)
        bsr     td_check_change
        move.l  TD_CUNIT,a0
        st      TD_BUSY
        move.b  #$FF,CIAB_DDRB
        bsr     td_select            ; d0 = PRB with the drive selected, motor bit as latched
        move.b  d0,d1
        bsr     td_seek
        move.l  TD_CUNIT,a0
        bsr     td_select
        or.b    #PRB_DESEL,d0
        move.b  d0,CIAB_PRB
        sf      TD_BUSY
        rts
.sk_bad:
        move.b  #IOERR_BADLENGTH,IO_ERROR(a2)
        rts

; TD_RAWREAD / TD_RAWWRITE (spec §4): io_Offset = track, io_Length = bytes (< 32768, odd byte dropped), io_Data =
; word-aligned chip buffer, not checked. Order: disk controller taken (disk.resource), motor on, track bound, seek
; (error 30), length bound, DMA of raw MFM words to/from io_Data (no sync word: arbitrary bit phase; IOTDF_INDEXSYNC =
; start at an index pulse), /CHNG checked before and after (29), /WPRO for a write (28), 140 ns precompensation on
; the inner tracks, 2 ms drain after a write. io_Actual is never written; the track cache is not used, except that a
; raw write drops the clean cached copy of the track it overwrites (our cache keeps several tracks: a stale copy
; would outlive the 1.3 single track buffer).
TD_RAWTICKS     EQU 100              ; 2 s: up to two index pulses then 0.52 s of DMA
td_cmd_rawread:
        moveq   #0,d7
        bra.s   td_raw
td_cmd_rawwrite:
        moveq   #1,d7
td_raw:
        bsr     td_check_change
        bsr     td_getunit
        move.l  IO_OFFSET(a2),d6     ; d6 = track
        bsr     td_motor_on          ; a0 = unit, d1 = PRB of the selected drive
        moveq   #IOERR_BADLENGTH,d5
        cmp.l   #TD_NTRACKS,d6
        bhs     .rw_end              ; out of range: the motor stays on
        bsr     td_seek
        move.l  d0,d5
        bne     .rw_end
        moveq   #IOERR_BADLENGTH,d5
        cmp.l   #TD_RAWMAX,IO_LENGTH(a2)
        bhs     .rw_end
        move.w  #INTF_DSKBLK,INTREQ
        move.w  #$4000,DSKLEN
        move.l  IO_DATA(a2),DSKPT
        move.w  #(DMAF_SETCLR|DMAF_DISK),DMACON
        moveq   #TDERR_DiskChanged,d5
        btst    #DSKB_CHANGE,CIAA_PRA_HW
        beq     .rw_end
        move.l  IO_LENGTH(a2),d0
        lsr.l   #1,d0
        or.w    #$8000,d0            ; DMAEN | words
        tst.l   d7
        beq.s   .rw_arm
        moveq   #TDERR_WriteProt,d5
        btst    #DSKB_PROT,CIAA_PRA_HW
        beq     .rw_end
        move.w  #ADKF_PRECOMPMASK,ADKCON
        cmp.l   #TD_PCTRACK,d6
        blo.s   .rw_nopc
        move.w  #(ADKF_SETCLR|ADKF_PRECOMP140),ADKCON
.rw_nopc:
        or.w    #$4000,d0            ; WRITE
.rw_arm:
        btst    #IOTDB_INDEXSYNC,IO_FLAGS(a2)
        beq.s   .rw_now
        move.l  TDB_CIAB(a4),d1
        beq.s   .rw_now              ; no ciab.resource: started at once
        ; Two index interrupts are awaited and the DMA starts at the second: the first one may be a FLG flag
        ; latched by an older pulse (our SetICR cannot clear it yet), so only the second is surely a fresh pulse.
        move.w  d0,TDB_IDXLEN(a4)
        move.b  #2,TDB_IDXCNT(a4)
        move.l  a6,-(sp)
        move.l  d1,a6
        moveq   #CIAICRF_FLG,d0
        jsr     CIA_LVO_SETICR(a6)
        move.l  #$80|CIAICRF_FLG,d0
        jsr     CIA_LVO_ABLEICR(a6)
        move.l  (sp)+,a6
        bra.s   .rw_wait
.rw_now:
        move.w  d0,DSKLEN
        move.w  d0,DSKLEN
.rw_wait:
        moveq   #TD_RAWTICKS,d0
        bsr     td_dmawaitn
        sne     d4                   ; d4 = $FF: end of DMA seen
        btst    #IOTDB_INDEXSYNC,IO_FLAGS(a2)
        beq.s   .rw_flg
        move.l  TDB_CIAB(a4),d0
        beq.s   .rw_flg
        clr.b   TDB_IDXCNT(a4)
        move.l  a6,-(sp)
        move.l  d0,a6
        moveq   #CIAICRF_FLG,d0
        jsr     CIA_LVO_ABLEICR(a6)  ; FLG off (already off if the DMA was started)
        move.l  (sp)+,a6
.rw_flg:
        tst.l   d7
        beq.s   .rw_tdown
        move.l  #800,d0              ; ~2 ms: the last word leaves the head
.rw_tail:
        subq.l  #1,d0
        bne.s   .rw_tail
.rw_tdown:
        move.w  #$4000,DSKLEN
        move.w  #INTF_DSKBLK,INTREQ
        moveq   #TDERR_NotSpec,d5
        tst.b   d4
        beq.s   .rw_end              ; no end of DMA (no disk turning, no index pulse)
        moveq   #TDERR_DiskChanged,d5
        btst    #DSKB_CHANGE,CIAA_PRA_HW
        beq.s   .rw_end
        moveq   #0,d5
.rw_end:
        move.b  #PRB_MOTOR_ON,CIAB_PRB ; deselect, motor left on (latched)
        move.l  TD_CUNIT,a0
        move.w  #TD_MOTORIDLE,TDU_MCNT(a0)
        sf      TD_BUSY
        bsr     td_giveunit
        move.b  d5,IO_ERROR(a2)
        tst.l   d7
        beq.s   .rw_ret
        moveq   #0,d0                ; raw write: the clean cached copy of this track is dropped
        move.b  d6,d0
        or.w    TDU_KEY(a0),d0
        lea     TD_CTRK,a0
        lea     TD_CDIRTY,a1
        moveq   #TD_NCACHE-1,d1
.rw_cache:
        cmp.w   (a0)+,d0
        bne.s   .rw_cnx
        tst.b   (a1)
        bne.s   .rw_cnx
        move.w  #$FFFF,-2(a0)
.rw_cnx:
        addq.l  #1,a1
        dbra    d1,.rw_cache
.rw_ret:
        rts

; td_index_int (disk.resource relay of the CIA-B FLG index pulse to the controller owner, a1 = device base, a6 =
; SysBase): at the last awaited pulse, starts the prepared raw DMA (DSKLEN written twice) and turns FLG off.
td_index_int:
        tst.b   TDB_IDXCNT(a1)
        beq.s   .ix_ret
        subq.b  #1,TDB_IDXCNT(a1)
        bne.s   .ix_ret
        move.w  TDB_IDXLEN(a1),d0
        move.w  d0,DSKLEN
        move.w  d0,DSKLEN
        move.l  a6,-(sp)
        move.l  TDB_CIAB(a1),a6
        moveq   #CIAICRF_FLG,d0
        jsr     CIA_LVO_ABLEICR(a6)
        move.l  (sp)+,a6
.ix_ret:
        rts

; td_getunit(a6 = SysBase): the disk controller is taken through disk.resource for the current unit (GetUnit; if
; another driver holds it, waits for the reply of the DRU on a reply port built on the stack, signal SIGB_SINGLE).
; Nests (TDB_HOLD): a track read inside a request that already holds the controller does not ask again.
; If the previous owner was another unit or driver, ADKCON's disk mode is reset (no WORDSYNC/MSBSYNC; MFM
; precompensation, 2 us cells). Clobbers d0/d1/a0/a1.
td_getunit:
        movem.l a2-a3/a5,-(sp)
        move.l  TD_BASEP,a0
        move.l  TDB_DRES(a0),d0
        beq     .gu_ret
        addq.b  #1,TDB_HOLD(a0)
        cmp.b   #1,TDB_HOLD(a0)
        bne     .gu_ret              ; already held by this request
        move.l  d0,a5                ; a5 = disk.resource
        lea     -MP_SIZE(sp),sp
        move.l  sp,a3                ; a3 = reply port
        move.b  #NT_MSGPORT,LN_TYPE(a3)
        move.b  #PA_SIGNAL,MP_FLAGS(a3)
        move.b  #SIGB_SINGLE,MP_SIGBIT(a3)
        move.l  EB_THISTASK(a6),MP_SIGTASK(a3)
        lea     MP_MSGLIST(a3),a0
        move.l  a0,LH_TAILPRED(a0)
        addq.l  #LH_TAIL,a0
        clr.l   (a0)
        move.l  a0,-LH_TAIL(a0)
        move.l  TD_CUNIT,a2
        lea     TDU_DRU(a2),a2       ; a2 = DRU of the unit
        move.l  a3,MN_REPLYPORT(a2)
.gu_try:
        move.l  a2,a1
        exg     a5,a6
        jsr     DR_LVO_GETUNIT(a6)
        exg     a5,a6
        tst.l   d0
        bne.s   .gu_got
.gu_wait:
        move.l  a3,a0
        jsr     LVO_GETMSG(a6)
        tst.l   d0
        bne.s   .gu_try
        moveq   #1<<SIGB_SINGLE,d0
        jsr     LVO_WAIT(a6)
        bra.s   .gu_wait
.gu_got:
        clr.l   MN_REPLYPORT(a2)
        lea     MP_SIZE(sp),sp
        cmp.l   a2,d0
        beq.s   .gu_ret
        move.w  #(ADKF_WORDSYNC|ADKF_MSBSYNC),ADKCON
        move.w  #(ADKF_SETCLR|ADKF_MFMPREC|ADKF_FAST),ADKCON
.gu_ret:
        movem.l (sp)+,a2-a3/a5
        rts

; td_giveunit(a6 = SysBase): the disk controller is given back to disk.resource when the outermost td_getunit ends.
; Preserves everything.
td_giveunit:
        movem.l d0-d1/a0-a1/a6,-(sp)
        move.l  TD_BASEP,a0
        move.l  TDB_DRES(a0),d0
        beq.s   .gv_ret
        subq.b  #1,TDB_HOLD(a0)
        bne.s   .gv_ret
        move.l  d0,a6
        jsr     DR_LVO_GIVEUNIT(a6)
.gv_ret:
        movem.l (sp)+,d0-d1/a0-a1/a6
        rts
td_cmd_ntracks:
        move.l  #TD_NTRACKS,IO_ACTUAL(a2)
        rts
td_cmd_chgnum:
        bsr     td_check_change
        move.l  TD_CUNIT,a0
        move.l  TDU_CHG(a0),IO_ACTUAL(a2)
        rts
; TD_CHANGESTATE: io_Actual = 0 if a floppy is in the drive. /CHNG stays low after an ejection as long as
; no head step has taken place with a floppy: motor stopped, a probe step (td_disk_present, the "click"
; of the empty drive) tells whether a floppy has been inserted since (the file system polls this every second).
td_cmd_chgstate:
        bsr     td_check_change
        bsr     td_sense
        btst    #DSKB_CHANGE,d1
        bne.s   .cs_in
        move.l  TD_CUNIT,a0
        tst.b   TDU_MOTOR(a0)
        bne.s   .cs_out
        bsr     td_present
        tst.l   d0
        beq.s   .cs_out
        bsr     td_check_change      ; /CHNG released by the probe step: insertion counted and signalled
        bra.s   .cs_in
.cs_out:
        moveq   #1,d0
        bra.s   .cs_set
.cs_in:
        moveq   #0,d0
.cs_set:
        move.l  d0,IO_ACTUAL(a2)
        rts
; TD_PROTSTATUS: io_Actual != 0 if the floppy is write-protected.
td_cmd_prot:
        bsr     td_sense
        moveq   #0,d0
        btst    #DSKB_PROT,d1
        bne.s   .pr_rw
        moveq   #-1,d0
.pr_rw:
        move.l  d0,IO_ACTUAL(a2)
        rts
; TD_MOTOR (raw-changeint §13): io_Length 0 = off (modified tracks stay in cache until CMD_UPDATE), any other value =
; on now; io_Actual = previous state, $FF on / 0 off; io_Error 0, also without a disk. Unlike 1.3, the motor still
; goes off after TD_MOTORIDLE idle ticks (td_motor_server): our file system only sends TD_MOTOR 0 after a write-back.
td_cmd_motor:
        move.l  TD_CUNIT,a0
        moveq   #0,d0
        tst.b   TDU_MOTOR(a0)
        beq.s   .mo_was
        move.w  #$FF,d0
.mo_was:
        move.l  d0,IO_ACTUAL(a2)
        tst.l   IO_LENGTH(a2)
        beq.s   .mo_off
        tst.b   TDU_MOTOR(a0)
        bne.s   .mo_ret
        bsr     td_getunit
        bsr     td_motor_on
        move.b  #PRB_MOTOR_ON,CIAB_PRB ; deselect, motor left on (latched)
        move.l  TD_CUNIT,a0
        move.w  #TD_MOTORIDLE,TDU_MCNT(a0)
        sf      TD_BUSY
        bra     td_giveunit
.mo_off:
        tst.b   TDU_MOTOR(a0)
        beq.s   .mo_ret
        jsr     LVO_DISABLE(a6)
        bsr     td_motor_off
        jsr     LVO_ENABLE(a6)
.mo_ret:
        rts
; CMD_CLEAR: the unit's cached tracks are forgotten, modified tracks included.
td_cmd_clear:
        bra     td_cache_drop
; CMD_UPDATE: the modified tracks are written to disk.
td_cmd_update:
        bsr     td_flush_all
        move.b  d0,IO_ERROR(a2)
        rts

; td_sense(a6) -> d1.b = CIA-A PRA read with the current drive selected (motor state kept): /CHNG, /WPRO...
; Clobbers d0/a0.
td_sense:
        jsr     LVO_DISABLE(a6)
        move.b  #$FF,CIAB_DDRB
        move.l  TD_CUNIT,a0
        bsr     td_select
        move.b  CIAA_PRA_HW,d1
        or.b    #PRB_DESEL,d0
        move.b  d0,CIAB_PRB
        jsr     LVO_ENABLE(a6)
        rts

; CMD_WRITE (io_Offset, io_Length multiples of 512): the sectors go into the cache tracks, marked modified;
; a partially covered track is read first. TD_FORMAT: whole tracks, never read, written immediately.
td_cmd_format:
        moveq   #1,d7
        bra.s   td_wr
td_cmd_write:
        moveq   #0,d7
td_wr:
        move.l  IO_OFFSET(a2),d3
        move.l  IO_LENGTH(a2),d2
        moveq   #0,d4
        move.l  d3,d0
        or.l    d2,d0
        and.l   #MFM_SECTSZ-1,d0
        bne     .wr_badlen
        tst.l   d7
        beq.s   .wr_lenok
        move.l  d3,d0                ; TD_FORMAT: whole tracks
        divu    #MFM_SECBUF,d0
        swap    d0
        tst.w   d0
        bne     .wr_badlen
        move.l  d2,d0
        divu    #MFM_SECBUF,d0
        swap    d0
        tst.w   d0
        bne     .wr_badlen
.wr_lenok:
        move.l  d3,d0
        add.l   d2,d0
        cmp.l   #TD_DISKBYTES,d0
        bhi     .wr_badlen
        bsr     td_check_change
        bsr     td_require           ; no floppy: 29 before anything is cached or written, TD_FORMAT included (the
        beq     .wr_absent           ; disk test comes before the protection one, trackdisk-write §7 steps 7-8)
        bsr     td_sense
        btst    #DSKB_PROT,d1
        beq     .wr_prot
        bsr     td_cachebuf          ; cache allocated (first access)
        beq     .wr_nomem
        move.l  IO_DATA(a2),a5
        tst.l   d2                   ; zero-length CMD_WRITE: the track at io_Offset is still loaded and marked
        bne.s   .wr_loop             ; modified, so the next UPDATE writes it (spec trackdisk-write §8, probe)
        tst.l   d7
        bne     .wr_done
        cmp.l   #TD_DISKBYTES,d3
        bhs     .wr_done
        bra.s   .wr_body
.wr_loop:
        tst.l   d2
        beq     .wr_done
.wr_body:
        move.l  d3,d0                ; track, byte in track, n = up to the end of the track
        lsr.l   #8,d0
        lsr.l   #1,d0
        divu.w  #MFM_NSECT,d0
        move.l  d0,d1
        clr.w   d1
        swap    d1
        and.l   #$FFFF,d0
        lsl.l   #8,d1
        add.l   d1,d1
        move.l  d1,d6                ; d6 = byte in track
        move.l  TD_CUNIT,a0
        or.w    TDU_KEY(a0),d0       ; d0 = cache key of the track
        move.l  #MFM_SECBUF,d5
        sub.l   d6,d5
        cmp.l   d2,d5
        bls.s   .wr_n
        move.l  d2,d5
.wr_n:
        bsr     td_cache_slot        ; d1 = slot, a3 = buffer; Z = track in cache
        beq.s   .wr_have
        tst.l   d6                   ; whole track replaced: no read
        bne.s   .wr_read
        cmp.l   #MFM_SECBUF,d5
        bne.s   .wr_read
        move.w  d0,-(sp)
        move.w  d1,d0                ; the reused slot is written first if it was modified
        bsr     td_flush_slot
        move.l  d0,a1
        move.w  (sp)+,d0
        cmp.w   #0,a1
        bne     .wr_err              ; it could not be: the request fails, the slot keeps its track
        lea     TD_CTRK,a0
        move.w  d1,d4
        add.w   d4,d4
        move.w  d0,0(a0,d4.w)
        moveq   #0,d4
        bra.s   .wr_have
.wr_read:
        bsr     td_fill              ; partially modified track: its complete contents first
        tst.l   d0
        bne.s   .wr_err              ; unreadable or incomplete: we do not write over it
.wr_have:
        move.l  a3,a1                ; copy into the cache
        add.l   d6,a1
        move.l  a5,a0
        move.l  d5,d0
        lsr.l   #2,d0
        beq.s   .wr_mark
        subq.l  #1,d0
.wr_cp:
        move.l  (a0)+,(a1)+
        dbra    d0,.wr_cp
.wr_mark:
        lea     TD_CDIRTY,a0
        st      0(a0,d1.w)
        add.l   d5,a5
        add.l   d5,d3
        tst.l   d7
        bne.s   .wr_noact
        add.l   d5,IO_ACTUAL(a2)
.wr_noact:
        sub.l   d5,d2
        bra     .wr_loop
.wr_done:
        tst.l   d7
        beq.s   .wr_ret
        bsr     td_flush_all         ; TD_FORMAT: write immediately
        move.b  d0,IO_ERROR(a2)
.wr_ret:
        rts
.wr_badlen:
        move.b  #IOERR_BADLENGTH,IO_ERROR(a2)
        rts
.wr_prot:
        move.b  #TDERR_WriteProt,IO_ERROR(a2)
        rts
.wr_err:
        move.l  a1,d0                ; read code of td_fill
        move.b  d0,IO_ERROR(a2)
        rts
.wr_absent:
        move.b  #TDERR_DiskChanged,IO_ERROR(a2)
        rts
.wr_nomem:
        move.b  #TDERR_NoMem,IO_ERROR(a2)
        rts

; td_require(a6): after td_check_change, a unit that last saw no floppy probes once (a step pulse re-arms /CHNG if
; one was inserted since, which is then counted). -> Z = 0 if a floppy is in the drive. Clobbers d0/d1/a0.
td_require:
        move.l  TD_CUNIT,a0
        tst.b   TDU_ABSENT(a0)
        beq.s   .rq_yes
        bsr     td_present
        tst.l   d0
        beq.s   .rq_ret
        bsr     td_check_change
.rq_yes:
        moveq   #1,d0
.rq_ret:
        rts

; td_cachebuf(a6): allocates the track cache at first access. TD_NCACHE slots in expansion fast memory, TD_NSLOW
; when the only fast memory is the A500 slow RAM at $C00000, otherwise a single slot (the footprint of the 1.3 track
; buffer). Chip and slow RAM are what programs count with AvailMem: on a 512 KB chip-only A500 the multi-track cache
; made Bubble Bobble fail to start, and 4 slots in slow RAM left the Workbench 17 KB short of 1.3 (issue #43).
; Z = 1 if impossible. Clobbers d0/d1/a0/a1.
td_cachebuf:
        tst.l   TD_CACHEBUF
        bne.s   .cb_ok
        move.l  #MEMF_FAST|MEMF_LARGEST,d1   ; asked first: a failing AllocMem expunges every unused library
        jsr     LVO_AVAILMEM(a6)               ; (mathffp among them, which the Workbench needs later)
        cmp.l   #MFM_SECBUF*TD_NCACHE,d0
        bcs.s   .cb_one
        move.l  #MFM_SECBUF*TD_NCACHE,d0
        moveq   #MEMF_FAST,d1
        jsr     LVO_ALLOCMEM(a6)
        move.w  #TD_NCACHE,TD_CNSLOTS
        tst.l   d0
        beq.s   .cb_one
        cmp.l   #SLOW_BASE,d0
        bcs.s   .cb_got
        cmp.l   #SLOW_BASE+SLOW_MAXBLK*SLOW_STEP,d0
        bcc.s   .cb_got
        move.l  d0,a1                ; slow RAM: given back for TD_NSLOW slots
        move.l  #MFM_SECBUF*TD_NCACHE,d0
        jsr     LVO_FREEMEM(a6)
        move.l  #MFM_SECBUF*TD_NSLOW,d0
        moveq   #MEMF_FAST,d1
        jsr     LVO_ALLOCMEM(a6)
        move.w  #TD_NSLOW,TD_CNSLOTS
        tst.l   d0
        bne.s   .cb_got
.cb_one:
        move.l  #MFM_SECBUF,d0
        moveq   #MEMF_PUBLIC,d1
        jsr     LVO_ALLOCMEM(a6)
        move.w  #1,TD_CNSLOTS
        tst.l   d0
        beq.s   .cb_ret
.cb_got:
        move.l  d0,TD_CACHEBUF
        bsr     td_cache_flush
.cb_ok:
        moveq   #1,d0                ; Z = 0
.cb_ret:
        rts

; td_lowmem(a6 = SysBase, under Forbid): called by AllocMem after a failure, before its retry. Gives the multi-slot
; cache back, TD_CNSLOTS slots (the next access allocates it again, or a single slot if memory stays short). Only when no drive access
; is under way (the device semaphore is free: the caller may be trackdisk itself, in td_cachebuf) and no slot waits
; for CMD_UPDATE. Preserves everything.
td_lowmem:
        movem.l d0-d1/a0-a1,-(sp)
        move.l  TD_CACHEBUF,d0
        beq.s   .lm_ret
        cmp.w   #1,TD_CNSLOTS
        bls.s   .lm_ret              ; a single slot is the 1.3 track buffer: kept
        lea     TD_CDIRTY,a0
        moveq   #TD_NCACHE-1,d1
.lm_dirty:
        tst.b   (a0)+
        bne.s   .lm_ret
        dbra    d1,.lm_dirty
        lea     EB_DEVICELIST(a6),a0
        lea     trackdisk_name(pc),a1
        jsr     LVO_FINDNAME(a6)
        tst.l   d0
        beq.s   .lm_ret
        move.l  d0,a0
        cmp.w   #-1,TDB_SEM+TD_SSQUEUE(a0)
        bne.s   .lm_ret
        move.l  TD_CACHEBUF,a1
        clr.l   TD_CACHEBUF
        bsr     td_cache_flush
        move.w  TD_CNSLOTS,d0
        mulu    #MFM_SECBUF,d0
        jsr     LVO_FREEMEM(a6)
.lm_ret:
        movem.l (sp)+,d0-d1/a0-a1
        rts

; td_fill(d0.w = cache key of a track of the current unit, d1.w = slot, a3 = its buffer, a6): the slot (written
; first if it was modified) receives the read and decoded track; it is only declared valid if its 11 sectors are
; good and carry that track.
; Incomplete track: reread up to TD_RETRIES times, the head recalibrated before the 4th and the 8th retry
; (trackdisk-write-v34 §5.2), the good sectors accumulating (a read of the wrong track cancels them). -> d0 = 0
; complete track, 1 incomplete (not cached; a0 = mask of the good sectors), -1 unreadable; a1 = read code of the
; last read (21-27) when the track is not complete. Preserves d1-d7/a2-a6.
td_fill:
        movem.l d1-d7/a2-a5,-(sp)
        move.w  d0,d6                ; d6 = key
        move.w  d1,d5                ; d5 = slot
        move.w  d5,d0
        bsr     td_flush_slot
        tst.l   d0
        bne     .fi_kept             ; a modified track that cannot be written keeps its slot
        lea     TD_CTRK,a0
        move.w  d5,d4
        add.w   d4,d4                ; d4 = offset of the slot
        move.w  #$FFFF,0(a0,d4.w)    ; empty as long as the track is not verified
        moveq   #0,d3                ; d3 = mask of the good sectors
        moveq   #TD_RETRIES,d2
.fi_try:
        cmp.w   #TD_RETRIES-4,d2
        beq.s   .fi_recal
        cmp.w   #TD_RETRIES-8,d2
        bne.s   .fi_read
.fi_recal:
        move.l  TD_CUNIT,a0
        sf      TDU_CYLOK(a0)
.fi_read:
        moveq   #0,d0
        move.b  d6,d0                ; track
        bsr     td_read_track        ; d0 = raw buffer | 0
        move.w  #TDERR_NoSecHdr,a4   ; a4 = read code (no buffer: nothing could be read)
        tst.l   d0
        beq.s   .fi_end
        move.l  d0,a0
        move.l  a3,a1
        bsr     td_decode_track      ; a0 = mask, d1 = track of the last valid sector, a1 = read code
        move.l  a1,a4
        move.l  a0,d0
        beq.s   .fi_free             ; nothing decoded: the buffer keeps the good sectors from before
        cmp.b   d6,d1
        beq.s   .fi_same
        move.w  #TDERR_BadSecID,a4
        moveq   #0,d3                ; wrong track: its sectors replaced the good ones
        move.l  TD_CUNIT,a0          ; and the head is not where we think (a program stepped the drive itself,
        sf      TDU_CYLOK(a0)        ; Cluedo): the next try recalibrates
        bra.s   .fi_free
.fi_same:
        move.l  a0,d0
        or.l    d0,d3
.fi_free:
        cmp.l   #TD_ALLSECT,d3
        beq.s   .fi_full
        dbra    d2,.fi_try
.fi_end:
        move.l  a4,a1
        moveq   #-1,d0
        tst.l   d3
        beq.s   .fi_ret              ; no good sector: unreadable
        move.l  d3,a0
        moveq   #1,d0
        bra.s   .fi_ret
.fi_full:
        lea     TD_CTRK,a0
        move.w  d6,0(a0,d4.w)
        moveq   #0,d0
        bra.s   .fi_ret
.fi_kept:
        move.l  d0,a1
        moveq   #-1,d0
.fi_ret:
        movem.l (sp)+,d1-d7/a2-a5
        rts

; td_flush_all(a6) -> d0 = 0 | trackdisk error: writes the modified tracks of the current unit. Preserves
; d1-d7/a0-a6.
td_flush_all:
        movem.l d1-d3/a0-a1,-(sp)
        move.l  TD_CUNIT,a0
        move.b  TDU_KEY(a0),d3       ; d3 = unit
        lea     TD_CTRK,a1
        moveq   #0,d2
        moveq   #0,d0
.fa_lp:
        cmp.w   TD_CNSLOTS,d0
        bhs.s   .fa_ret
        cmp.b   (a1),d3
        bne.s   .fa_next
        move.l  d0,-(sp)
        bsr.s   td_flush_slot
        tst.l   d2
        bne.s   .fa_keep
        move.l  d0,d2                ; first error kept
.fa_keep:
        move.l  (sp)+,d0
.fa_next:
        addq.l  #2,a1
        addq.w  #1,d0
        bra.s   .fa_lp
.fa_ret:
        move.l  d2,d0
        movem.l (sp)+,d1-d3/a0-a1
        rts

; td_flush_slot(d0.w = slot, a6) -> d0 = 0 | error: if the slot is modified, its track is MFM-encoded and
; written on the drive the slot belongs to (an evicted slot may be another unit's), then declared clean. No floppy
; in that drive: TDERR_DiskChanged, the slot stays modified.
; Preserves d1-d7/a0-a6.
td_flush_slot:
        movem.l d1-d7/a0-a5,-(sp)
        move.l  TD_CUNIT,-(sp)
        move.w  d0,d5
        lea     TD_CDIRTY,a0
        tst.b   0(a0,d5.w)
        beq     .fs_ok
        lea     TD_CTRK,a0
        move.w  d5,d6
        add.w   d6,d6
        move.w  0(a0,d6.w),d6        ; d6 = key
        cmp.w   #$FFFF,d6
        beq     .fs_ok
        moveq   #0,d0
        move.w  d6,d0
        lsr.w   #8,d0
        mulu    #TDU_UNITSZ,d0
        move.l  TD_BASEP,a0
        lea     TDU_UNIT0(a0,d0.w),a0
        move.l  a0,TD_CUNIT
        bsr     td_check_change
        bsr     td_require
        beq.s   .fs_absent           ; no floppy: the track stays modified, for the file system to decide
        lea     TD_CDIRTY,a0
        tst.b   0(a0,d5.w)
        beq.s   .fs_ok
        sf      0(a0,d5.w)
        and.w   #$FF,d6              ; d6 = track
        bsr     td_dmabuf            ; MFM track in chip memory (the DMA only sees chip)
        beq.s   .fs_nomem
        move.l  d0,a4
        moveq   #0,d0
        move.w  d5,d0
        mulu    #MFM_SECBUF,d0
        move.l  TD_CACHEBUF,a0
        add.l   d0,a0
        move.l  a4,a1
        move.w  d6,d0
        bsr     td_encode_track
        moveq   #0,d0
        move.w  d6,d0
        move.l  a4,a0
        bsr     td_write_track       ; d0 = 0 | error
        bra.s   .fs_ret
.fs_nomem:
        lea     TD_CDIRTY,a0         ; nothing written: the track remains to be written
        st      0(a0,d5.w)
        moveq   #TDERR_NotSpec,d0
        bra.s   .fs_ret
.fs_absent:
        moveq   #TDERR_DiskChanged,d0
        bra.s   .fs_ret
.fs_ok:
        moveq   #0,d0
.fs_ret:
        move.l  (sp)+,TD_CUNIT
        movem.l (sp)+,d1-d7/a0-a5
        rts

; td_encode_track(a0 = 11 decoded sectors, a1 = TD_WRBYTES destination, d0.w = track): track in AmigaDOS format.
; Guard; then per sector: preamble (encoded 0), sync $4489 $4489, header $FF.track.sector.(11 - sector) and label
; (16 null bytes) in odd bits then even bits, header checksum, data checksum, data (odd then
; even); the checksums are the exclusive OR of the encoded longs (data bits). The clock bits are then set
; (1 between two null data bits), except in the sync words. Preserves d2-d7/a2-a6.
td_encode_track:
        movem.l d2-d7/a2-a5,-(sp)
        move.l  a0,a3                ; a3 = sectors
        move.l  a1,a2                ; a2 = output
        move.w  d0,d7                ; d7 = track
        move.l  #MFM_MASK,d6
        move.w  #TD_WRGAP/4-1,d1
.en_gap:
        move.l  #$AAAAAAAA,(a2)+     ; encoded zeros
        dbra    d1,.en_gap
        moveq   #0,d5                ; d5 = sector
.en_sec:
        move.l  a2,a4                ; a4 = start of the sector
        clr.l   (a2)+                ; preamble: two words of zeros
        move.l  #$44894489,(a2)+
        moveq   #-1,d0               ; header
        move.b  d7,d0
        lsl.w   #8,d0
        move.b  d5,d0
        lsl.l   #8,d0
        moveq   #MFM_NSECT,d1
        sub.b   d5,d1
        move.b  d1,d0
        bsr.s   .en_long
        moveq   #7,d1                ; label
.en_lab:
        clr.l   (a2)+
        dbra    d1,.en_lab
        lea     8(a4),a0             ; header checksum: 10 longs
        moveq   #0,d0
        moveq   #9,d1
.en_hs:
        move.l  (a0)+,d2
        eor.l   d2,d0
        dbra    d1,.en_hs
        bsr.s   .en_long
        lea     8(a2),a1             ; data: odd then even, checksum along the way
        lea     512(a1),a5
        move.l  a3,a0
        moveq   #0,d4
        move.w  #127,d1
.en_dat:
        move.l  (a0)+,d0
        move.l  d0,d2
        lsr.l   #1,d2
        and.l   d6,d2
        move.l  d2,(a1)+
        eor.l   d2,d4
        and.l   d6,d0
        move.l  d0,(a5)+
        eor.l   d0,d4
        dbra    d1,.en_dat
        move.l  d4,d0                ; data checksum
        bsr.s   .en_long
        lea     1024(a2),a2
        lea     MFM_SECTSZ(a3),a3
        move.l  a4,a0                ; clock: preamble (after the previous long), then after the sync
        moveq   #1,d0
        move.l  -4(a4),d1
        bsr.s   .en_clock
        lea     8(a4),a0
        move.w  #(TD_SECRAW-8)/4,d0
        move.l  #$44894489,d1
        bsr.s   .en_clock
        addq.w  #1,d5
        cmp.w   #MFM_NSECT,d5
        blo     .en_sec
        move.w  #TD_WRTAIL,(a2)+     ; tail word
        movem.l (sp)+,d2-d7/a2-a5
        rts
.en_long:                            ; d0 -> (a2)+: odd bits then even bits. Clobbers d2.
        move.l  d0,d2
        lsr.l   #1,d2
        and.l   d6,d2
        move.l  d2,(a2)+
        and.l   d6,d0
        move.l  d0,(a2)+
        rts
.en_clock:                           ; a0 = longs (data bits), d0.w = count, d1 = previous long
        movem.l d2-d4,-(sp)
        subq.w  #1,d0
.ec_lp:
        move.l  (a0),d2
        and.l   d6,d2
        move.l  d2,d3
        add.l   d3,d3                ; next neighbour (bit k-1 into k)
        move.l  d2,d4
        lsr.l   #1,d1                ; X = last bit of the previous long
        roxr.l  #1,d4                ; previous neighbour (bit k+1 into k), that bit into bit 31
        or.l    d4,d3
        or.l    d6,d3                ; clock bits only: ~(neighbours | data mask) = no neighbour set
        not.l   d3
        or.l    d3,d2
        move.l  d2,(a0)+
        move.l  d2,d1
        dbra    d0,.ec_lp
        movem.l (sp)+,d2-d4
        rts

; td_write_track(d0 = track, a0 = MFM track in chip, TD_WRBYTES, a6) -> d0 = 0 | error: positioning, protection
; check, write DMA (140 ns precompensation on the inner cylinders), wait for the end then for the last word.
td_write_track:
        movem.l d2/d3/d6/a2,-(sp)
        move.l  d0,d6
        move.l  a0,a2
        bsr     td_getunit
        bsr     td_position
        btst    #DSKB_PROT,CIAA_PRA_HW
        bne.s   .wt_rw
        moveq   #TDERR_WriteProt,d2
        bra.s   .wt_stop
.wt_rw:
        move.w  #INTF_DSKBLK,INTREQ
        move.w  #$7F00,ADKCON        ; precompensation, MFM, rate, sync: cleared (audio bits intact)
        move.w  #(ADKF_SETCLR|ADKF_MFMPREC|ADKF_FAST),d0
        cmp.w   #TD_PCTRACK,d6
        blo.s   .wt_pc
        or.w    #ADKF_PRECOMP140,d0
.wt_pc:
        move.w  d0,ADKCON
        move.l  a2,DSKPT
        move.w  #$4000,DSKLEN
        move.w  #(DMAF_SETCLR|DMAF_DISK),DMACON
        move.w  #($C000|TD_WRWORDS),DSKLEN   ; DMAEN | WRITE | length
        move.w  #($C000|TD_WRWORDS),DSKLEN
        bsr     td_dmawait
        bne.s   .wt_end
        moveq   #TDERR_NotSpec,d2
        bra.s   .wt_stop
.wt_end:
        move.l  #800,d0              ; ~2 ms: the last word leaves the head
.wt_tail:
        subq.l  #1,d0
        bne.s   .wt_tail
        moveq   #0,d2
.wt_stop:
        move.w  #$4000,DSKLEN
        move.w  #INTF_DSKBLK,INTREQ
        move.b  #PRB_MOTOR_ON,CIAB_PRB
        move.l  TD_CUNIT,a0
        move.w  #TD_MOTORIDLE,TDU_MCNT(a0)
        sf      TD_BUSY
        bsr     td_giveunit
        move.l  d2,d0
        movem.l (sp)+,d2/d3/d6/a2
        rts

; td_disk_present(a6 = SysBase) -> d0 = -1 if a floppy is in DF0, 0 otherwise (insert-disk screen; takes the
; device semaphore: the file-handlers poll their drives meanwhile). Clobbers d0/d1.
td_disk_present:
        movem.l a0-a2,-(sp)
        move.l  TD_BASEP,a2
        lea     TDB_SEM(a2),a0
        jsr     LVO_OBTAINSEMAPHORE(a6)
        lea     TDU_UNIT0(a2),a0
        move.l  a0,TD_CUNIT
        bsr.s   td_present
        lea     TDB_SEM(a2),a0
        move.l  d0,-(sp)
        jsr     LVO_RELEASESEMAPHORE(a6)
        move.l  (sp)+,d0
        movem.l (sp)+,a0-a2
        rts
; td_present(a6 = SysBase) -> d0 = -1 if a floppy is in the current drive, 0 otherwise. /CHNG high: floppy present.
; Low: a step pulse re-arms the latch if a floppy has been inserted (the drive "clicks" like a Kickstart waiting
; for a floppy), then /CHNG is reread. Motor off; the head position is then considered unknown.
; Called outside any read, under Disable (step pulses on CIA-B). Clobbers d0/d1/a0.
td_present:
        jsr     LVO_DISABLE(a6)
        move.l  TD_CUNIT,a0
        move.b  #$FF,CIAB_DDRB
        move.b  #PRB_OFF,CIAB_PRB
        move.b  TDU_SEL(a0),CIAB_PRB ; drive selected, motor latched OFF
        sf      TDU_MOTOR(a0)
        btst    #DSKB_CHANGE,CIAA_PRA_HW
        bne.s   .dp_yes
        moveq   #0,d1                ; one step: inwards on track 0, otherwise outwards
        btst    #DSKB_TRACK0,CIAA_PRA_HW
        bne.s   .dp_out
        moveq   #CIAF_DSKDIREC,d1    ; direction IN = bit 1 at 0
.dp_out:
        move.b  TDU_SEL(a0),d0
        sub.b   d1,d0
        move.b  d0,CIAB_PRB          ; direction set, /STEP high
        bsr.s   .dp_dly
        subq.b  #1,d0
        move.b  d0,CIAB_PRB          ; /STEP low: the step
        bsr.s   .dp_dly
        addq.b  #1,d0
        move.b  d0,CIAB_PRB          ; /STEP released
        bsr.s   .dp_dly
        sf      TDU_CYLOK(a0)
        btst    #DSKB_CHANGE,CIAA_PRA_HW
        bne.s   .dp_yes
        move.b  #PRB_OFF,CIAB_PRB
        jsr     LVO_ENABLE(a6)
        moveq   #0,d0
        rts
.dp_yes:
        move.b  #PRB_OFF,CIAB_PRB
        jsr     LVO_ENABLE(a6)
        moveq   #-1,d0
        rts
.dp_dly:
        move.l  #TD_STEP_DLY,d1
.dp_dl:
        subq.l  #1,d1
        bne.s   .dp_dl
        rts

; td_decode_track(rawbuf a0, sectorbuf a1) -> d0 = number of DISTINCT sectors decoded+verified (header AND data
; checksums OK), a0 = their mask (bit n = sector n), d1 = track of the last valid sector, a1 = read code: 0 for
; 11 good sectors, else the first defect met in rotation order (trackdisk-write §10.3): 27 when the first sector
; found has a bad header (format, number, checksum), then 22 (preamble or syncs not at the 1088-byte pitch after a
; good sector, where no gap starts), 24 header sum, 23 sector id, 25 data sum; 26 if the damaged ones were only
; missing, 21 if no sector was found. Unlike 1.3 the good sectors are still decoded, and kept across retries.
; Scans the raw track for the $4489 syncs; for each sector: decodes info (combines odd/even),
; checks format=$FF and sector number < 11, checks the header checksum (XOR of the 10 MFM info+label longs & MASK
; == stored decoded checksum) and the data checksum (XOR of the 256 MFM data longs & MASK), then decodes the 512
; data bytes into sectorbuf + number*512. Format locked by Python round-trip. a6 not used.
td_decode_track:
        movem.l d2-d7/a2-a5,-(sp)
        clr.l   -(sp)                ; (sp).w = first defect (read code) | 0; 2(sp).b = a sector was found;
                                     ; 3(sp).b = the current sector is the first one found
        move.l  a1,a4                ; a4 = sectorbuf base
        lea     (TD_RAWBYTES-TD_SECBODY)(a0),a2 ; a2 = last possible header start: header + data in the
                                     ; buffer (a long track starting before the gap ends flush with the buffer)
        moveq   #0,d7                ; d7 = mask of the valid sectors
        moveq   #0,d5                ; d5 = track number of the last valid sector (returned in d1 -> B2b seek oracle)
.sc_loop:
        cmp.l   a2,a0
        bcc     .sc_done             ; p >= end -> finished
        cmp.w   #$4489,(a0)
        bne     .sc_adv              ; not a sync -> advance by 2
.sc_skipsync:
        addq.l  #2,a0                ; skip the consecutive $4489s (2 sync words)
        cmp.w   #$4489,(a0)
        beq.s   .sc_skipsync
        cmp.l   a2,a0
        bhi     .sc_done             ; sector cut by the end of the buffer
        move.l  a0,a3                ; a3 = sector header (info_odd)
        sf      3(sp)
        tst.b   2(sp)
        bne.s   .sc_hdrd
        st      2(sp)
        st      3(sp)
.sc_hdrd:
        ; decode info = combine(info_odd, info_even)
        move.l  (a3),d0
        and.l   #MFM_MASK,d0
        add.l   d0,d0                ; <<1
        move.l  4(a3),d1
        and.l   #MFM_MASK,d1
        or.l    d1,d0                ; d0 = decoded info
        move.l  d0,d4                ; d4 = info (survives the checksum loops; used for the track number if valid)
        move.l  d0,d1
        rol.l   #8,d1
        cmp.b   #$FF,d1              ; format == $FF?
        bne     .sc_id
        move.l  d0,d6
        lsr.l   #8,d6
        and.l   #$FF,d6              ; d6 = sector number
        cmp.l   #MFM_NSECT,d6
        bcc     .sc_id               ; sector >= 11 -> ignore
        ; header checksum: XOR of the 10 longs (info+label) & MASK
        moveq   #0,d2
        move.l  a3,a5
        moveq   #10-1,d1
.sc_hc:
        move.l  (a5)+,d3
        eor.l   d3,d2
        dbra    d1,.sc_hc
        and.l   #MFM_MASK,d2         ; d2 = computed header checksum
        move.l  40(a3),d0            ; stored decoded = combine(hdrchk_odd, hdrchk_even)
        and.l   #MFM_MASK,d0
        add.l   d0,d0
        move.l  44(a3),d1
        and.l   #MFM_MASK,d1
        or.l    d1,d0
        cmp.l   d2,d0
        bne     .sc_hdr              ; invalid header checksum -> ignore
        ; data checksum: XOR of the 256 longs (data odd+even) & MASK
        moveq   #0,d2
        lea     56(a3),a5
        moveq   #256/4-1,d1
.sc_dc:
        move.l  (a5)+,d3
        eor.l   d3,d2
        move.l  (a5)+,d3
        eor.l   d3,d2
        move.l  (a5)+,d3
        eor.l   d3,d2
        move.l  (a5)+,d3
        eor.l   d3,d2
        dbra    d1,.sc_dc
        and.l   #MFM_MASK,d2         ; d2 = computed data checksum
        move.l  48(a3),d0           ; stored decoded = combine(datachk_odd, datachk_even)
        and.l   #MFM_MASK,d0
        add.l   d0,d0
        move.l  52(a3),d1
        and.l   #MFM_MASK,d1
        or.l    d1,d0
        cmp.l   d2,d0
        bne     .sc_dat              ; invalid data checksum -> ignore
        ; decode the 512 data bytes (128 longs) into sectorbuf + sector*512
        move.l  a0,-(sp)            ; save the scan pointer (a0 reused as the even walker)
        move.l  d6,d0
        lsl.l   #8,d0               ; sector * 256
        add.l   d0,d0               ; * 2 -> sector * 512 (lsl #9 forbidden: max #8)
        move.l  a4,a1
        add.l   d0,a1               ; a1 = destination
        lea     56(a3),a5          ; a5 = data_odd[0]
        lea     (56+512)(a3),a0    ; a0 = data_even[0]
        move.l  #MFM_MASK,d2        ; d2 = mask (the data checksum is no longer needed)
        moveq   #128/4-1,d1
.sc_data:
        rept    4
        move.l  (a5)+,d0
        and.l   d2,d0
                ifeq    MFM_BAD_DECODE
        add.l   d0,d0               ; <<1 (correct combine)
                endc                ; RED MFM_BAD_DECODE: skips the <<1 -> wrong data -> sector 0 != "DOS\0"
        move.l  (a0)+,d3
        and.l   d2,d3
        or.l    d3,d0
        move.l  d0,(a1)+
        endr
        dbra    d1,.sc_data
        move.l  (sp)+,a0            ; restore the scan pointer
        bset    d6,d7              ; valid sector (a sector reread at the end of the buffer only counts once)
        move.l  d4,d5              ; track number of this sector = (info>>16)&$FF
        swap    d5
        and.l   #$FF,d5            ; d5 = track (seek oracle: must equal the requested track)
        lea     1080(a3),a0        ; skip this sector (header 56 + data 1024) -> scan towards the next sync
        lea     1088(a3),a5        ; the next sector at the 1088-byte pitch: preamble (zero data) then two
        cmp.l   a2,a5              ; syncs, unless the gap starts there (encoded zeros)
        bhi     .sc_loop
        cmp.l   #$44894489,-4(a5)
        bne.s   .sc_pre
        move.l  -8(a5),d0
        and.l   #MFM_MASK,d0
        beq     .sc_loop
.sc_pre:
        move.l  (a5),d0
        and.l   #MFM_MASK,d0
        beq     .sc_loop           ; gap: no sector expected there
        moveq   #TDERR_BadSecPreamble,d0
        bra.s   .sc_bad1
.sc_id:
        moveq   #TDERR_BadSecID,d0
        bra.s   .sc_bad
.sc_hdr:
        moveq   #TDERR_BadHdrSum,d0
.sc_bad:
        tst.b   3(sp)              ; the first sector found: its header decides (27)
        beq.s   .sc_bad1
        moveq   #TDERR_BadSecHdr,d0
        bra.s   .sc_bad1
.sc_dat:
        moveq   #TDERR_BadSecSum,d0
.sc_bad1:
        tst.w   (sp)               ; the first defect met wins
        bne.s   .sc_adv
        move.w  d0,(sp)
.sc_adv:
        addq.l  #2,a0
        bra     .sc_loop
.sc_done:
        moveq   #0,d0              ; d0 = number of valid sectors (bits of the mask)
        move.l  d7,d1
.sc_cnt:
        lsr.l   #1,d1
        bcc.s   .sc_cnt0
        addq.l  #1,d0
.sc_cnt0:
        tst.l   d1
        bne.s   .sc_cnt
        move.l  (sp)+,d3           ; first defect
        clr.w   d3
        swap    d3
        cmp.w   #TD_ALLSECT,d7
        bne.s   .sc_err
        moveq   #0,d3              ; complete track: no error
        bra.s   .sc_code
.sc_err:
        tst.w   d3
        bne.s   .sc_code
        moveq   #TDERR_NoSecHdr,d3 ; no damaged sector seen: no mark at all, or good sectors but too few
        tst.l   d7
        beq.s   .sc_code
        moveq   #TDERR_TooFewSecs,d3
.sc_code:
        move.l  d3,a1              ; a1 = read code (trackdisk-write-v34 §5.6), 0 = 11 good sectors
        move.l  d7,a0              ; a0 = mask
        move.l  d5,d1              ; d1 = track number (of the last valid sector) -> B2b seek oracle
        movem.l (sp)+,d2-d7/a2-a5
        rts
trackdisk_end:
