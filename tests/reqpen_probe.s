; tests/reqpen_probe.s - pens and screen of dos's "Please insert volume" requester (issue #48). A program that points
; pr_WindowPtr at a window of its own custom screen gets the requester on that screen, drawn in that screen's palette.
; The probe opens a lores 3-plane custom screen whose 8 colours are all different (one per pen), a borderless backdrop
; window on it, then Lock("NoSuchVol:") so that dos asks for the volume. The harness (tests/reqpen_probe.sh) captures
; the screen and maps every colour of the requester back to its pen.
; Argument "s": colour 2 = colour 1 (the palette of the issue's first screenshot, where the body text vanished).
; Argument "b": pr_WindowPtr = 0 while the custom screen is in front (CloseWorkBench tried first): which screen gets
; the requester.
; Serial: "RQPN CWB <d0>" (variant b), "RQPN REQ" just before the Lock, "RQPN LOCK <d0>" after Cancel, "RQPN END".
; Build: vasmm68k_mot -Fhunkexe -kick1hunks -o build/reqpen/reqpen_probe tests/reqpen_probe.s

SERDAT   EQU $DFF030
SERDATR  EQU $DFF018
PR_WINDOWPTR EQU $B8
SC_VIEWPORT EQU $2C

start:  move.b  #'a',variant
        subq.l  #1,d0
        bmi.s   .arg
        move.b  (a0),variant
.arg:   cmp.b   #'s',variant
        bne.s   .pal
        move.w  colours+2(pc),colours+4
.pal:   move.l  4.w,a6
        lea     gfxname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)
        move.l  d0,gfxbase
        beq     quit
        lea     intname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)
        move.l  d0,intbase
        beq     quit
        lea     dosname(pc),a1
        moveq   #0,d0
        jsr     -552(a6)
        move.l  d0,dosbase
        beq     quit

        move.l  intbase(pc),a6
        lea     newscreen(pc),a0
        jsr     -198(a6)                ; OpenScreen
        move.l  d0,screen
        beq     quit
        move.l  d0,a0
        lea     SC_VIEWPORT(a0),a0
        lea     colours(pc),a1
        moveq   #8,d0
        move.l  gfxbase(pc),a6
        jsr     -192(a6)                ; LoadRGB4
        lea     newwindow(pc),a0
        move.l  screen(pc),30(a0)       ; nw_Screen
        move.l  intbase(pc),a6
        jsr     -204(a6)                ; OpenWindow
        move.l  d0,window
        beq     closescr

        move.l  window(pc),d1
        cmp.b   #'b',variant
        bne.s   .wptr
        jsr     -78(a6)                 ; CloseWorkBench
        move.l  d0,-(sp)
        lea     m_cwb(pc),a0
        bsr     puts
        move.l  (sp)+,d0
        bsr     hex8
        lea     m_nl(pc),a0
        bsr     puts
        move.l  screen(pc),a0
        jsr     -252(a6)                ; ScreenToFront
        moveq   #0,d1
.wptr:  move.l  4.w,a0
        move.l  276(a0),a0
        move.l  d1,PR_WINDOWPTR(a0)
        lea     m_req(pc),a0
        bsr     puts
        move.l  dosbase(pc),a6
        move.l  #volname,d1
        moveq   #-2,d2                  ; ACCESS_READ
        jsr     -84(a6)                 ; Lock
        move.l  d0,-(sp)
        lea     m_lock(pc),a0
        bsr     puts
        move.l  (sp)+,d0
        bsr     hex8
        lea     m_nl(pc),a0
        bsr     puts
        move.l  4.w,a0
        move.l  276(a0),a0
        clr.l   PR_WINDOWPTR(a0)
        move.l  intbase(pc),a6
        move.l  window(pc),a0
        jsr     -72(a6)                 ; CloseWindow
closescr:
        move.l  intbase(pc),a6
        move.l  screen(pc),a0
        jsr     -66(a6)                 ; CloseScreen
        jsr     -210(a6)                ; OpenWorkBench (variant b may have closed it)
quit:   lea     m_end(pc),a0
        bsr.s   puts
        moveq   #0,d0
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

; black, white, red, green, blue, yellow, magenta, cyan: pen n is colour n
colours: dc.w   $000,$FFF,$F00,$0F0,$00F,$FF0,$F0F,$0FF
newscreen:
        dc.w    0,0,320,200,3           ; LeftEdge, TopEdge, Width, Height, Depth
        dc.b    0,1                     ; DetailPen, BlockPen
        dc.w    0,$000F                 ; ViewModes (lores), Type CUSTOMSCREEN
        dc.l    0,scrtitle,0,0          ; Font, DefaultTitle, Gadgets, CustomBitMap
newwindow:
        dc.w    0,12,320,188            ; LeftEdge, TopEdge, Width, Height (below the screen title bar)
        dc.b    -1,-1                   ; DetailPen, BlockPen: the screen's
        dc.l    0                       ; IDCMPFlags
        dc.l    $0900                   ; BORDERLESS | BACKDROP
        dc.l    0,0,0,0,0               ; FirstGadget, CheckMark, Title, Screen (set at run time), BitMap
        dc.w    0,0,0,0,$000F           ; Min/Max sizes, Type CUSTOMSCREEN

gfxname: dc.b   "graphics.library",0
intname: dc.b   "intuition.library",0
dosname: dc.b   "dos.library",0
scrtitle: dc.b  "RQPN",0
volname: dc.b   "NoSuchVol:",0
m_cwb:  dc.b    "RQPN CWB ",0
m_req:  dc.b    "RQPN REQ",13,10,0
m_lock: dc.b    "RQPN LOCK ",0
m_end:  dc.b    "RQPN END",13,10,0
m_nl:   dc.b    13,10,0
variant: dc.b   0
        even
gfxbase: dc.l   0
intbase: dc.l   0
dosbase: dc.l   0
screen: dc.l    0
window: dc.l    0
