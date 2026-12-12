; tests/dskblk_probe.s - a program that takes the disk controller through disk.resource GetUnit and runs its own
; disk DMA must get the end-of-DMA (DSKBLK) interrupt in its DiscResourceUnit's dru_DiscBlock, with exec's a0
; (custom chips) intact (spec resources-v34 §2.3). Defender of the Crown reads a track this way; its wait never
; ended while trackdisk owned the DSKBLK vector.
; Serial: "DSKB GETUNIT <d0>", "DSKB HANDLER OK <a0 seen by the handler>" or "DSKB HANDLER FAIL", "DSKB END".
; Build: vasmm68k_mot -Fhunkexe -kick1hunks -o build/dskblk/dskblk_probe tests/dskblk_probe.s

SERDAT   EQU $DFF030
SERDATR  EQU $DFF018
DSKPT    EQU $DFF020
DSKLEN   EQU $DFF024
DSKSYNC  EQU $DFF07E
INTENA   EQU $DFF09A
INTREQ   EQU $DFF09C
ADKCON   EQU $DFF09E
CIAB_PRB EQU $BFD100
BUFSIZE  EQU 12800

start:  move.l  4.w,a6
        lea     dosname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)                ; OpenLibrary
        move.l  d0,dosbase
        beq     done
        lea     drname(pc),a1
        jsr     -498(a6)                ; OpenResource
        move.l  d0,drbase
        beq     fail
        move.l  #BUFSIZE,d0
        moveq   #2,d1                   ; MEMF_CHIP
        jsr     -198(a6)                ; AllocMem
        move.l  d0,buffer
        beq     fail
        moveq   #-1,d0
        jsr     -330(a6)                ; AllocSignal
        move.b  d0,port+15              ; mp_SigBit
        bmi     fail
        move.l  276(a6),port+16         ; mp_SigTask = this task
        lea     port+20,a0              ; empty message list
        move.l  a0,8(a0)
        addq.l  #4,a0
        move.l  a0,-4(a0)
        lea     dru(pc),a0
        move.l  #port,14(a0)            ; mn_ReplyPort
        move.l  #blkint,20+18(a0)       ; dru_DiscBlock.is_Code
.get:   lea     dru(pc),a1
        move.l  drbase(pc),a6
        jsr     -18(a6)                 ; GetUnit
        move.l  4.w,a6
        tst.l   d0
        bne.s   .got
        moveq   #0,d0                   ; busy: wait for our DRU to come back, then try again
        move.b  port+15,d1
        bset    d1,d0
        jsr     -318(a6)                ; Wait
        lea     port,a0
        jsr     -372(a6)                ; GetMsg
        bra.s   .get
.got:   move.l  d0,-(sp)
        lea     m_get(pc),a0
        bsr     puts
        move.l  (sp)+,d0
        bsr     hex8
        lea     m_nl(pc),a0
        bsr     puts
        move.b  #$7F,CIAB_PRB           ; motor on, nothing selected
        move.b  #$77,CIAB_PRB           ; DF0 selected: latches its motor on
        move.l  dosbase(pc),a6
        moveq   #25,d1
        jsr     -198(a6)                ; Delay: spin-up
        move.w  #$7F00,ADKCON
        move.w  #$9500,ADKCON           ; MFM precompensation, 2 us cells, WORDSYNC
        move.w  #$4489,DSKSYNC
        move.l  buffer(pc),DSKPT
        move.w  #$0002,INTREQ
        move.w  #$8002,INTENA           ; DSKBLK on
        move.w  #$4000,DSKLEN
        move.w  #$8000+BUFSIZE/2,DSKLEN
        move.w  #$8000+BUFSIZE/2,DSKLEN
        moveq   #50,d5                  ; up to 2 s
.poll:  tst.b   seen
        bne.s   .end
        moveq   #2,d1
        jsr     -198(a6)                ; Delay
        subq.w  #1,d5
        bne.s   .poll
.end:   lea     m_hw(pc),a0             ; INTREQR, INTENAR, DSKBYTR at the end of the wait
        bsr     puts
        move.w  $DFF01E,d0
        swap    d0
        move.w  $DFF01C,d0
        bsr     hex8
        lea     m_sp(pc),a0
        bsr     puts
        moveq   #0,d0
        move.w  $DFF01A,d0
        bsr     hex8
        lea     m_nl(pc),a0
        bsr     puts
        move.w  #$4000,DSKLEN
        move.w  #$0002,INTENA
        move.l  drbase(pc),a6
        jsr     -24(a6)                 ; GiveUnit (deselects the drive)
        tst.b   seen
        beq.s   fail
        lea     m_ok(pc),a0
        bsr.s   puts
        move.l  seen_a0(pc),d0
        bsr.s   hex8
        lea     m_nl(pc),a0
        bra.s   out
fail:   lea     m_fail(pc),a0
out:    bsr.s   puts
done:   lea     m_end(pc),a0
        bsr.s   puts
        moveq   #0,d0
        rts

; dru_DiscBlock handler (interrupt): notes a0 and that it ran; stops the DMA through exec's a0.
blkint: move.l  a0,seen_a0
        st      seen
        move.w  #$0002,INTENA
        rts

puts:   move.b  (a0)+,d1
        beq.s   .pe
.pw:    btst    #5,SERDATR
        beq.s   .pw
        and.w   #$FF,d1
        or.w    #$100,d1
        move.w  d1,SERDAT
        bra.s   puts
.pe:    rts
hex8:   movem.l d0/d2/a0,-(sp)
        moveq   #7,d2
.hx:    rol.l   #4,d0
        move.l  d0,-(sp)
        and.w   #15,d0
        lea     hbuf(pc),a0
        move.b  hexd(pc,d0.w),(a0)
        bsr.s   puts
        move.l  (sp)+,d0
        dbra    d2,.hx
        movem.l (sp)+,d0/d2/a0
        rts
hexd:   dc.b    "0123456789ABCDEF"
hbuf:   dc.b    0,0

dosname: dc.b   "dos.library",0
drname: dc.b    "disk.resource",0
m_get:  dc.b    "DSKB GETUNIT ",0
m_ok:   dc.b    "DSKB HANDLER OK ",0
m_fail: dc.b    "DSKB HANDLER FAIL",13,10,0
m_end:  dc.b    "DSKB END",13,10,0
m_nl:   dc.b    13,10,0
m_hw:   dc.b    "DSKB HW ",0
m_sp:   dc.b    " ",0
seen:   dc.b    0
        even
seen_a0: dc.l   0
dosbase: dc.l   0
drbase: dc.l    0
buffer: dc.l    0
port:   dcb.b   34,0                    ; struct MsgPort (signal, this task)
        even
dru:    dcb.b   $56,0                   ; struct DiscResourceUnit
