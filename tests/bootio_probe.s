; tests/bootio_probe.s - what a bootblock may expect from the IORequest the strap passes in A1 and from trackdisk
; (issue #49). Raw boot code (vasm -Fbin), installed at offset +12 by tests/patch_bootblock.py.
;   UNIT       io_Unit is the unit OpenDevice(trackdisk.device, 0) returns: Batman Rises finds its boot drive by it
;   PORT       mn_ReplyPort is a port of the running task
;   CHIP       the request and the bootblock are in chip RAM (uae-hd-boot-v34 section 3, item 1)
;   STACK      DoIO of an uncached track on the passed request uses at most 128 bytes of the caller's stack: Eon
;              keeps no more above the data it needs after the read
;   CONTENDED  the same while another task's read holds the drive
; Serial (SERDAT, so that the production ROM shows it): "BIO <name> OK|FAIL [<stack bytes used>]", then "BIO END".
; Returns like the standard bootblock (D0 = 0, A0 = rt_Init of dos.library): the boot goes on.

SERDAT   EQU $DFF030
SERDATR  EQU $DFF018
LIMIT    EQU 128                     ; stack bytes allowed below the caller's SP
TRACK    EQU 11*512

        rsreset
V_IO     rs.b 48                     ; the probe's own request
V_CIO    rs.b 48                     ; the contender's
V_TCB    rs.b 92
V_BUSY   rs.w 1                      ; != 0 while the contender is in DoIO
V_BUF    rs.b 1024
V_CBUF   rs.b 512
V_CSTK   rs.b 1024
V_CTOP   rs.b 0
V_GUARD  rs.b 1024                   ; filled with a pattern; the small stack starts at its end
V_TOP    rs.b 0
V_SIZE   rs.b 0

start:  movem.l d2-d7/a2-a5,-(sp)
        move.l  a1,a4                ; a4 = the strap's request
        move.l  #V_SIZE,d0
        move.l  #$10002,d1           ; MEMF_CHIP|MEMF_CLEAR
        jsr     -198(a6)             ; AllocMem
        tst.l   d0
        beq     .end
        move.l  d0,a5
        lea     vars(pc),a0
        move.l  a5,(a0)

        lea     tdname(pc),a0
        moveq   #0,d0
        moveq   #0,d1
        lea     V_IO(a5),a1
        jsr     -444(a6)             ; OpenDevice
        tst.l   d0
        bne.s   .unit
        move.l  24(a4),d1
        cmp.l   V_IO+24(a5),d1
.unit:  seq     d0
        lea     m_unit(pc),a0
        bsr     report
        bsr     newline

        sf      d0
        move.l  14(a4),d1            ; mn_ReplyPort
        beq.s   .port
        move.l  d1,a0
        move.l  16(a0),d1            ; mp_SigTask
        cmp.l   276(a6),d1
        seq     d0
.port:  lea     m_port(pc),a0
        bsr     report
        bsr     newline

        move.l  a4,a1
        jsr     -534(a6)             ; TypeOfMem
        btst    #1,d0
        sne     d0
        lea     m_chip(pc),a0
        bsr     report
        bsr     newline

        move.l  #20*TRACK,d0
        bsr     small
        lea     m_stack(pc),a0
        bsr     report
        bsr     used

        lea     V_CIO(a5),a0         ; contender: a task above the strap that reads another track
        move.l  V_IO+20(a5),20(a0)
        move.l  V_IO+24(a5),24(a0)
        move.w  #2,28(a0)
        move.l  #512,36(a0)
        lea     V_CBUF(a5),a1
        move.l  a1,40(a0)
        move.l  #120*TRACK,44(a0)
        lea     V_TCB(a5),a1
        move.w  #$0114,8(a1)         ; NT_TASK, priority 20
        lea     V_CTOP(a5),a0
        move.l  a0,54(a1)            ; tc_SPReg
        move.l  a0,62(a1)            ; tc_SPUpper
        lea     V_CSTK(a5),a0
        move.l  a0,58(a1)            ; tc_SPLower
        lea     contender(pc),a2
        sub.l   a3,a3
        jsr     -282(a6)             ; AddTask: it runs at once, up to its wait for the disk DMA
        move.w  V_BUSY(a5),d6
        move.l  #40*TRACK,d0
        bsr     small
        tst.w   d6                   ; the drive was free: nothing proven
        bne.s   .cont
        sf      d0
.cont:  lea     m_cont(pc),a0
        bsr     report
        bsr     used
.end:   jsr     -132(a6)             ; Forbid
        lea     m_end(pc),a0
        bsr     puts
        jsr     -138(a6)             ; Permit
        lea     dosname(pc),a1
        jsr     -96(a6)              ; FindResident
        move.l  d0,a0
        move.l  22(a0),a0            ; rt_Init
        moveq   #0,d0
        movem.l (sp)+,d2-d7/a2-a5
        rts

contender:
        move.l  4.w,a6
        move.l  vars(pc),a5
        st      V_BUSY(a5)
        lea     V_CIO(a5),a1
        jsr     -456(a6)             ; DoIO
        clr.w   V_BUSY(a5)
        moveq   #0,d0
        jsr     -318(a6)             ; Wait(0): for ever

; small(d0 = disk offset): CMD_READ of 1024 bytes on the strap's request from a small stack -> d0.b = success within
; LIMIT, d5 = stack bytes used below the caller's SP (return address of DoIO included)
small:  move.w  #2,28(a4)            ; CMD_READ
        move.l  #1024,36(a4)
        lea     V_BUF(a5),a0
        move.l  a0,40(a4)
        move.l  d0,44(a4)
        lea     V_GUARD(a5),a0
        move.w  #1024/4-1,d1
.fill:  move.l  #$A5A5A5A5,(a0)+
        dbra    d1,.fill
        move.l  sp,d7
        move.l  a0,sp                ; = V_TOP
        move.l  a4,a1
        jsr     -456(a6)             ; DoIO
        move.l  d7,sp
        lea     V_GUARD(a5),a0
.scan:  cmp.b   #$A5,(a0)+
        beq.s   .scan
        subq.l  #1,a0
        lea     V_TOP(a5),a1
        move.l  a1,d5
        sub.l   a0,d5
        tst.l   d0
        bne.s   .bad
        cmp.l   #1024,32(a4)         ; io_Actual
        bne.s   .bad
        cmp.w   #LIMIT,d5
        sls     d0
        rts
.bad:   sf      d0
        rts

; report(a0 = name, d0.b = 0: FAIL): under Forbid up to newline (the dev ROM's tasks print too)
report: jsr     -132(a6)             ; Forbid
        move.b  d0,d4
        move.l  a0,-(sp)
        lea     m_bio(pc),a0
        bsr.s   puts
        move.l  (sp)+,a0
        bsr.s   puts
        lea     m_ok(pc),a0
        tst.b   d4
        bne.s   puts
        lea     m_fail(pc),a0
        bra.s   puts
; used(d5): " <4 hex digits>" and a new line
used:   moveq   #' ',d0
        bsr.s   putc
        moveq   #3,d3
.dig:   rol.w   #4,d5
        moveq   #15,d0
        and.w   d5,d0
        move.b  hexdig(pc,d0.w),d0
        bsr.s   putc
        dbra    d3,.dig
newline:
        lea     m_nl(pc),a0
        bsr.s   puts
        jmp     -138(a6)             ; Permit
puts:   move.b  (a0)+,d0
        beq.s   .ret
        bsr.s   putc
        bra.s   puts
.ret:   rts
putc:   move.w  SERDATR,d1
        btst    #13,d1               ; TBE
        beq.s   putc
        and.w   #$FF,d0
        or.w    #$100,d0
        move.w  d0,SERDAT
        rts

vars:    dc.l   0
hexdig:  dc.b   "0123456789ABCDEF"
tdname:  dc.b   "trackdisk.device",0
dosname: dc.b   "dos.library",0
m_bio:   dc.b   "BIO ",0
m_unit:  dc.b   "UNIT",0
m_port:  dc.b   "PORT",0
m_chip:  dc.b   "CHIP",0
m_stack: dc.b   "STACK",0
m_cont:  dc.b   "CONTENDED",0
m_ok:    dc.b   " OK",0
m_fail:  dc.b   " FAIL",0
m_end:   dc.b   "BIO END"
m_nl:    dc.b   13,10,0
         even
