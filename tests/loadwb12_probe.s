; tests/loadwb12_probe.s - starts the Workbench the way LoadWb 1.2 does (docs/analysis/workbench-task-v34.md §1.5):
; FindResident("workbench.task"), CreateProc("workbench.task", pri 1, seglist = (tag+26)>>2, stack 5000), no startup
; message. Argument "d": seglist = (tag+34)>>2, as LoadWb 1.2 -debug does. The Workbench must not wait for a message
; then: within 20 s a BACKDROP window must be open on the Workbench screen (the desktop).
; Serial: "LWB12 CREATEPROC <d0>", then "LWB12 DESKTOP OK" or "LWB12 DESKTOP FAIL", then "LWB12 END".
; Build: vasmm68k_mot -Fhunkexe -kick1hunks -o build/loadwb12/loadwb12_probe tests/loadwb12_probe.s

SERDAT   EQU $DFF030
SERDATR  EQU $DFF018

start:  moveq   #26,d7                  ; d7 = offset of the entry in the tag
        subq.l  #1,d0
        bmi.s   .arg
        cmp.b   #'d',(a0)
        bne.s   .arg
        moveq   #34,d7
.arg:   move.l  4.w,a6
        lea     dosname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)                ; OpenLibrary
        move.l  d0,dosbase
        beq     fail
        lea     intname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)
        move.l  d0,intbase
        beq     fail
        lea     wbtask(pc),a1
        jsr     -96(a6)                 ; FindResident
        tst.l   d0
        beq     fail
        add.l   d7,d0
        asr.l   #2,d0
        move.l  d0,d3                   ; seglist
        move.l  #wbtask,d1
        moveq   #1,d2
        move.l  #5000,d4
        move.l  dosbase(pc),a6
        jsr     -138(a6)                ; CreateProc
        move.l  d0,-(sp)
        lea     m_cp(pc),a0
        bsr     puts
        move.l  (sp)+,d0
        bsr     hex8
        lea     m_nl(pc),a0
        bsr     puts
        moveq   #20,d5                  ; up to 20 checks, one per second
.poll:  move.l  dosbase(pc),a6
        moveq   #50,d1
        jsr     -198(a6)                ; Delay
        bsr.s   desktop
        bne.s   ok
        subq.w  #1,d5
        bne.s   .poll
fail:   lea     m_fail(pc),a0
        bra.s   done
ok:     lea     m_ok(pc),a0
done:   bsr.s   puts
        lea     m_end(pc),a0
        bsr.s   puts
        moveq   #0,d0
        rts

; desktop() -> Z clear if a BACKDROP window is open on a WBENCHSCREEN screen. Walks the screen list under Forbid.
desktop:
        move.l  4.w,a6
        jsr     -132(a6)                ; Forbid
        moveq   #0,d0
        move.l  intbase(pc),a0
        move.l  60(a0),a0               ; IntuitionBase->FirstScreen
.scr:   move.l  a0,d1
        beq.s   .out
        move.w  20(a0),d1               ; Screen->Flags
        and.w   #$000F,d1
        cmp.w   #1,d1                   ; WBENCHSCREEN
        bne.s   .nexts
        move.l  4(a0),a1                ; Screen->FirstWindow
.win:   move.l  a1,d1
        beq.s   .nexts
        btst    #0,24+2(a1)             ; Window->Flags & BACKDROP ($0100)
        bne.s   .found
        move.l  (a1),a1
        bra.s   .win
.nexts: move.l  (a0),a0
        bra.s   .scr
.found: moveq   #1,d0
.out:   move.l  d0,-(sp)
        jsr     -138(a6)                ; Permit
        move.l  (sp)+,d0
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
intname: dc.b   "intuition.library",0
wbtask: dc.b    "workbench.task",0
m_cp:   dc.b    "LWB12 CREATEPROC ",0
m_ok:   dc.b    "LWB12 DESKTOP OK",13,10,0
m_fail: dc.b    "LWB12 DESKTOP FAIL",13,10,0
m_end:  dc.b    "LWB12 END",13,10,0
m_nl:   dc.b    13,10,0
        even
dosbase: dc.l   0
intbase: dc.l   0
