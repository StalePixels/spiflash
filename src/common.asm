; ***************************************************************************
; * Code shared by SPIFLASH and BOOTCORE                                    *
; ***************************************************************************
;
; Flash access uses an interface the core marks "internal use only"
; (ports.txt, port 0xE7 bit 7). It needs config mode (NextReg 0x03 bits 2:0 =
; 111), which spi_xfer enters and leaves around each SPI command, with
; interrupts off. esxDOS is only ever called with config mode off.
;
; Each tool that includes this file defines:
;   msg_usage   its usage text
;   cleanup     what to undo on every exit, also from errh_handler
;   argbuf      a 256-byte buffer for one command line argument
; and includes defs.asm before any code. A tool that writes the flash with
; write_flash also defines:
;   buffer        CHUNK_SIZE bytes of file data, on a 256-byte boundary
;   CHUNK_SIZE    bytes read from the file at a time, a multiple of 256
;   pagebuf       256 bytes, one flash page read back
;   msg_guard     the error when guard_cmd refuses an address
;   print_target  prints what is written ("Slot N"), for the messages
;   msg_bad_at    printed after print_target when the verify fails; it
;                 ends with msg_bad_hex, BAD_HEX_BYTES * 2 hex digits that
;                 report_mismatch fills in with the address

; ***************************************************************************
; * Start-up                                                                *
; ***************************************************************************

; Save SP and the programmed CPU speed. Call first, from the entry point.
; HL is kept.
save_state:
        pop     de                      ; return address
        ld      (saved_sp),sp
        push    de
        ex      de,hl
        ld      bc,NR_SELECT
        ld      a,NR_CPU_SPEED
        out     (c),a
        inc     b
        in      a,(c)
        and     3                       ; bits 1:0 = programmed speed
        ld      (saved_speed),a
        ex      de,hl
        ret

; Check that config mode is off and keep the machine type to return to.
check_machine_type:
        ld      a,NR_MACHINE_TYPE
        call    read_nextreg
        and     7
        ld      hl,msg_bad_type
        jp      z,err_custom            ; 0: config mode is already on
        cp      5
        jp      nc,err_custom
        ld      (machine_type),a        ; 1-4, written back to leave config mode
        ret

; Run at 28 MHz and catch BASIC errors raised inside RST $10.
go_turbo:
        nextreg NR_CPU_SPEED,SPEED_28MHZ
        ld      hl,errh_handler
        ESX     M_ERRH
        ret

; Read the JEDEC ID into idbuf. Returns Z if no chip answered: an ID of
; 00 00 00 or FF FF FF.
read_jedec:
        ld      hl,cmdbuf
        ld      (hl),FLASH_READ_ID
        ld      hl,idbuf
        ld      (xfer_dest),hl
        ld      b,1                     ; command, no address
        ld      d,3                     ; maker, type, capacity
        ld      e,1
        call    spi_xfer

        ld      hl,idbuf
        ld      a,(hl)
        inc     hl
        cp      (hl)
        ret     nz
        inc     hl
        cp      (hl)
        ret     nz
        or      a
        ret     z
        inc     a
        ret

; ***************************************************************************
; * Exits                                                                   *
; ***************************************************************************

err_custom:                             ; HL = message, last char bit 7 set
        xor     a
        scf
        jr      exit

err_esx:                                ; A = esxDOS error code
        scf
        ; fall through to exit

exit:
        ld      sp,(saved_sp)
        push    af
        push    hl
        call    cleanup
        pop     hl
        pop     af
        ret

show_usage:
        ld      hl,msg_usage
        call    print_msg
        and     a
        jr      exit

; Entered by NextZXOS when a BASIC error (such as BREAK at a scroll? prompt)
; happens inside RST $10. A = BASIC error code - 1.
errh_handler:
        ld      sp,(saved_sp)
        push    af
        call    cleanup
        pop     af
        ld      h,a
        ld      l,$cf                   ; RST $08 opcode
        ld      (RAMRST),hl
        ld      hl,0
        ESX     M_ERRH                  ; back to the standard handler
        rst     $18                     ; raise the error from ROM3
        dw      RAMRST

; Close the file in handle if it is open, and restore the CPU speed.
close_and_restore:
        ld      a,(handle)
        cp      $ff
        jr      z,.closed
        ld      hl,handle
        ld      (hl),$ff
        ESX     F_CLOSE
.closed:
        ld      a,(saved_speed)
        nextreg NR_CPU_SPEED,a
        ret

; ***************************************************************************
; * Flash access                                                            *
; ***************************************************************************

; Send the B bytes at cmdbuf to the flash. Then:
;   E != 0: read E blocks of D bytes (D = 0: 256) to (xfer_dest).
;   E = 0:  send D pages of 256 bytes from (xfer_dest); D = 0 sends nothing.
; Each call is one flash command: the flash is selected at the start and
; deselected at the end. Config mode is on only inside this routine, with
; interrupts off.
;
; The SPI master (spi_master.vhd) runs one byte in 16 CPU clocks and ignores
; a port 0xEB access that comes before that. OTIR and INIR space their port
; accesses 21 clocks apart; keep at least 16 clocks between the other ones.
spi_xfer:
        ld      a,i                     ; P/V = IFF2
        jp      pe,.int_state
        ld      a,i                     ; again: an interrupt accepted during
                                        ; the first read can show P/V = 0
.int_state:
        push    af
        di
        nextreg NR_MACHINE_TYPE,CONFIG_MODE_ON
        ld      a,CS_FLASH
        out     (PORT_SPI_CS),a

        ld      hl,cmdbuf
        ld      c,PORT_SPI_DATA
        otir                            ; send command and address
        ld      hl,(xfer_dest)
        ld      a,e
        or      a
        jr      z,.send
        in      a,(c)                   ; clock the first byte in
.block:
        ld      b,d
        nop
        inir
        dec     e
        jr      nz,.block
        jr      .deselect

.send:
        ld      a,d
        or      a
        jr      z,.deselect
.page:
        ld      b,0                     ; 256 bytes
        otir
        dec     d
        jr      nz,.page

.deselect:
        ld      a,CS_NONE
        out     (PORT_SPI_CS),a
        ld      a,(machine_type)
        nextreg NR_MACHINE_TYPE,a       ; leave config mode
        pop     af
        ret     po                      ; interrupts were off
        ei
        ret

; The address guard. C = command with a 3-byte address, B = the same
; command with a 4-byte address. Puts the command and the flash address of
; page first_page + cur_page in cmdbuf, and returns B = bytes to send.
; Stops with an error if the address is outside [first_page, end_page), or
; if an erase does not start on a 32K block. Both tools set a range that
; starts on a block and holds whole blocks, so an erase that starts inside
; it ends inside it.
guard_cmd:
        ld      hl,(first_page)
        ld      de,(cur_page)
        add     hl,de
        ld      a,(first_page + 2)
        ld      d,a
        ld      a,(cur_page + 2)
        adc     a,d
        ld      (abs_page),hl
        ld      (abs_page + 2),a

        push    bc
        ld      b,a                     ; below end_page
        ld      de,(end_page)
        or      a
        sbc     hl,de
        ld      a,b
        ld      hl,end_page + 2
        sbc     a,(hl)
        jr      nc,.refuse
        ld      hl,(abs_page)           ; not below first_page
        ld      de,(first_page)
        or      a
        sbc     hl,de
        ld      a,(abs_page + 2)
        ld      hl,first_page + 2
        sbc     a,(hl)
        jr      c,.refuse
        pop     bc

        ld      a,c
        cp      FLASH_ERASE32
        jr      nz,.aligned
        ld      a,(abs_page)
        and     PAGES_PER_BLOCK - 1
        jr      nz,.refuse
.aligned:
        ld      hl,cmdbuf
        ld      a,(addr4b)
        or      a
        jr      z,.three
        ld      (hl),b
        inc     hl
        ld      a,(abs_page + 2)        ; A31-A24
        ld      (hl),a
        inc     hl
        ld      b,5
        jr      .rest
.three:
        ld      a,(abs_page + 2)        ; must be 0 with a 3-byte address
        or      a
        jr      nz,.refuse
        ld      (hl),c
        inc     hl
        ld      b,4
.rest:
        ld      a,(abs_page + 1)        ; A23-A16
        ld      (hl),a
        inc     hl
        ld      a,(abs_page)            ; A15-A8
        ld      (hl),a
        inc     hl
        ld      (hl),0                  ; A7-A0
        ret
.refuse:
        ld      hl,msg_guard
        jp      err_custom

; Send the one-byte flash command in A.
flash_cmd:
        ld      (cmdbuf),a
        ld      b,1
        ld      de,0
        jp      spi_xfer

; Poll the status register until the busy bit clears.
wait_ready:
        ld      a,POLL_LIMIT
        ld      (poll_high),a
        ld      hl,0
.poll:
        push    hl
        ld      a,FLASH_STATUS
        ld      (cmdbuf),a
        ld      hl,status
        ld      (xfer_dest),hl
        ld      b,1
        ld      de,$0101                ; read 1 block of 1 byte
        call    spi_xfer
        pop     hl
        ld      a,(status)
        rra
        ret     nc
        dec     hl
        ld      a,h
        or      l
        jr      nz,.poll
        ld      a,(poll_high)
        dec     a
        ld      (poll_high),a
        jr      nz,.poll
        ld      hl,msg_timeout
        jp      err_custom

; ***************************************************************************
; * Flash write: erase, program, verify                                     *
; ***************************************************************************

; Write the open file to the flash from first_page, with the sequence the
; NextZXOS firmware uses (flashw.c):
;   each 32K block:  0x06 write enable, 0x52/0x5C block erase, poll 0x05
;                    until bit 0 clears, 0x04 write disable
;   each 256 bytes:  0x06, 0x02/0x12 page program, poll 0x05, 0x04
; then read the range back and compare it with the file, unless
; skip_verify is set. The second command of each pair takes a 4-byte
; address; it is used when addr4b is set.
;
; Needs handle, file_pages (not 0), first_page, end_page and addr4b. Every
; erase, program and read address goes through guard_cmd. Returns only when
; the flash holds the file, or with skip_verify, when the file is
; programmed; any error exits, and from the erase on, sets incomplete first.
write_flash:
        ld      a,$ff                   ; no scroll? prompt from here on
        ld      (SCR_CT),a

; Erase the 32K blocks the file needs. From here on, an error leaves the
; flash incomplete.
        ld      a,1
        ld      (incomplete),a

        call    blocks_end
        ld      (erase_end),hl
        ld      (erase_end + 2),a
        ex      de,hl
        ld      hl,msg_erase
        call    status_start
.erase:
        ld      a,FLASH_WREN
        call    flash_cmd
        ld      bc,(FLASH_ERASE32_4B << 8) | FLASH_ERASE32
        call    guard_cmd
        ld      de,0                    ; no data
        call    spi_xfer
        call    wait_ready
        ld      a,FLASH_WRDI
        call    flash_cmd
        ld      hl,(cur_page)
        ld      de,PAGES_PER_BLOCK
        add     hl,de
        ld      (cur_page),hl
        jr      nc,.erase_nc
        ld      hl,cur_page + 2
        inc     (hl)
.erase_nc:
        call    progress
        ld      de,erase_end
        call    cur_page_is
        jr      nz,.erase
        call    status_end

; Program the file from first_page.
        call    rewind
        ld      hl,msg_write
        call    status_file
.wchunk:
        call    read_file_chunk
        jr      z,.wdone
        ld      (page_ptr),hl
.wpage:
        ld      a,FLASH_WREN
        call    flash_cmd
        ld      bc,(FLASH_PROG4B << 8) | FLASH_PROG
        call    guard_cmd
        ld      hl,(page_ptr)
        ld      (xfer_dest),hl
        ld      de,$0100                ; send 1 page
        call    spi_xfer
        call    wait_ready
        ld      a,FLASH_WRDI
        call    flash_cmd
        ld      hl,page_ptr + 1
        inc     (hl)
        call    next_page
        ld      hl,count
        dec     (hl)
        jr      nz,.wpage
        jr      .wchunk
.wdone:
        call    check_all_pages
        call    status_end
        ld      a,(skip_verify)
        or      a
        ret     nz

; Read the range back and compare it with the file.
        call    rewind
        ld      hl,msg_verify
        call    status_file
.vchunk:
        call    read_file_chunk
        jr      z,.vdone
        ld      (page_ptr),hl
.vpage:
        ld      bc,(FLASH_READ4B << 8) | FLASH_READ
        call    guard_cmd
        ld      hl,pagebuf
        ld      (xfer_dest),hl
        ld      de,$0001                ; read 1 block of 256 bytes
        call    spi_xfer

        ld      hl,(chunk_left)         ; bytes to compare in this page
        ld      b,0                     ; 256
        ld      a,h
        or      a
        jr      nz,.full
        ld      b,l
.full:
        ld      hl,(page_ptr)
        ld      de,pagebuf
        ld      c,0                     ; offset in the page
.compare:
        ld      a,(de)
        cp      (hl)
        jr      nz,report_mismatch
        inc     hl
        inc     de
        inc     c
        djnz    .compare

        ld      hl,(chunk_left)
        ld      a,h
        or      a
        jr      z,.last
        dec     h
        ld      (chunk_left),hl
        ld      hl,page_ptr + 1
        inc     (hl)
        call    next_page
        ld      hl,count
        dec     (hl)
        jr      nz,.vpage
        jr      .vchunk
.last:
        call    next_page
        jr      .vchunk

.vdone:
        call    check_all_pages
        jp      status_end

; The verify found a difference at byte C of page cur_page. Print the
; address, cur_page * 256 + C, and stop.
report_mismatch:
        ld      de,msg_bad_hex
        ld      hl,cur_page + BAD_HEX_BYTES - 2
        ld      b,BAD_HEX_BYTES - 1
.page:
        ld      a,(hl)
        call    hex_byte
        dec     hl
        djnz    .page
        ld      a,c
        call    hex_byte
        ld      a,13
        rst     $10
        call    print_target
        ld      hl,msg_bad_at
        call    print_msg
        ld      hl,msg_verify_fail
        jp      err_custom

; On every exit of a tool that writes: report a flash left incomplete, or
; else end an open status line, then close the file and restore the CPU
; speed. The flag is cleared first, so
; an error while printing the report cannot print it again.
cleanup_write:
        ld      a,(incomplete)
        or      a
        jr      nz,.report
        call    status_close
        jp      close_and_restore
.report:
        xor     a
        ld      (incomplete),a
        ld      a,13
        rst     $10
        call    print_target
        ld      hl,msg_incomplete
        call    print_msg
        jp      close_and_restore

; Close the file after a good write, so cleanup no longer reports the
; flash incomplete.
write_done:
        ld      a,(handle)
        ld      hl,handle
        ld      (hl),$ff
        ESX     F_CLOSE
        xor     a
        ld      (incomplete),a
        ret

; Set file_pages to the size of the open file in 256-byte pages, rounded
; up. Returns it in A:HL (A = bits 23-16).
get_file_pages:
        ld      a,(handle)
        ld      hl,statbuf
        ESX     F_FSTAT
        jp      c,err_esx
        ld      hl,(statbuf + 8)        ; size bits 23-8
        ld      a,(statbuf + 10)        ; size bits 31-24
        ld      c,a
        ld      a,(statbuf + 7)         ; size bits 7-0
        or      a
        jr      z,.whole
        inc     hl
        ld      a,h
        or      l
        jr      nz,.whole
        inc     c
        jr      nz,.whole
        dec     c                       ; above 2^32 - 256: keep the most
        dec     hl
.whole:
        ld      (file_pages),hl
        ld      a,c
        ld      (file_pages + 2),a
        ret

; Return A:HL = file_pages rounded up to whole 32K blocks.
blocks_end:
        ld      hl,(file_pages)
        ld      a,(file_pages + 2)
        ld      de,PAGES_PER_BLOCK - 1
        add     hl,de
        adc     a,0
        ld      e,a
        ld      a,l
        and     $100 - PAGES_PER_BLOCK
        ld      l,a
        ld      a,e
        ret

; Set cur_page to 0: the first page of the range.
first_page_rel:
        ld      hl,0
        ld      (cur_page),hl
        xor     a
        ld      (cur_page + 2),a
        ret

; Z if cur_page equals the 3-byte page number at DE.
cur_page_is:
        ld      hl,cur_page
        ld      b,3
.byte:
        ld      a,(de)
        cp      (hl)
        ret     nz
        inc     hl
        inc     de
        djnz    .byte
        ret

; Set the file position back to the start.
rewind:
        ld      a,(handle)
        ld      bc,0
        ld      de,0
        ld      l,0                     ; from the start
        ESX     F_SEEK
        jp      c,err_esx
        ret

; Read the next chunk of the file into buffer. Returns Z at the end of the
; file. Otherwise returns HL = buffer, chunk_left = bytes read, and count =
; pages in the chunk; the last page is padded with $FF.
read_file_chunk:
        ld      a,(handle)
        ld      hl,buffer
        ld      bc,CHUNK_SIZE
        ESX     F_READ
        jp      c,err_esx
        ld      (chunk_left),bc
        ld      a,b
        or      c
        ret     z
        ld      hl,buffer
        add     hl,bc
.pad:
        ld      a,l
        or      a
        jr      z,.padded
        ld      (hl),$ff
        inc     hl
        jr      .pad
.padded:
        ld      a,h
        sub     buffer >> 8
        ld      (count),a               ; NZ
        ld      hl,buffer
        ret

; Move on to the next page, and update the status line every 128K.
next_page:
        ld      hl,(cur_page)
        inc     hl
        ld      (cur_page),hl
        ld      a,h
        or      l
        jr      nz,progress
        ld      hl,cur_page + 2
        inc     (hl)
        ; fall through to progress

; Update the status line when cur_page is a multiple of 512 pages (128K).
progress:
        ld      a,(cur_page)
        or      a
        ret     nz
        ld      a,(cur_page + 1)
        and     1
        ret     nz
        jp      status_show

; Every page of the file must have been handled.
check_all_pages:
        ld      de,file_pages
        call    cur_page_is
        ret     z
        ld      hl,msg_changed
        jp      err_custom

; ***************************************************************************
; * Status line                                                             *
; ***************************************************************************

; Each phase (Read, Erase, Write, Verify) shows one line that is printed
; again over itself as the work goes on:
;
;   Write 12.5MB/32MB (85KB/s)
;
; Pages done (cur_page) and the phase total are shown in whole KB below
; 1 MB, and in MB with one decimal from 1 MB up, with a trailing ".0"
; dropped. Both are rounded down. The speed is the bytes done in the phase
; over the frames since it started; with no frame yet, it is left out.
; Each update goes back to the start of the line with backspaces (code 8)
; and pads with spaces, so that a shorter line covers a longer one. The
; cursor stays at the end of the line, so any later message starts after a
; newline.

; Start a phase: HL = phase name (ends with 0), A:DE = total pages. Sets
; cur_page to 0 and prints the first line.
status_start:
        ld      (st_name),hl
        ld      (st_total),de
        ld      (st_total + 2),a
        ld      a,1
        ld      (st_open),a
        xor     a
        ld      (st_len),a
        ld      hl,(FRAMES)
        ld      (st_start),hl
        call    first_page_rel
        jr      status_show

; Start a phase over the whole file: HL = phase name.
status_file:
        ld      de,(file_pages)
        ld      a,(file_pages + 2)
        jr      status_start

; Show the line once more with the final count, then end it.
status_end:
        call    status_show
        ; fall through to status_close

; End the status line with a newline, if one is open.
status_close:
        ld      hl,st_open
        ld      a,(hl)
        or      a
        ret     z
        ld      (hl),0
        ld      a,13
        rst     $10
        ret

; Build the line in st_line and print it over the last one.
status_show:
        ld      de,st_line
        ld      hl,(st_name)
.name:
        ld      a,(hl)
        or      a
        jr      z,.named
        ld      (de),a
        inc     hl
        inc     de
        jr      .name
.named:
        ld      a,' '
        ld      (de),a
        inc     de
        ld      hl,(cur_page)
        ld      a,(cur_page + 2)
        call    fmt_size
        ld      a,'/'
        ld      (de),a
        inc     de
        ld      hl,(st_total)
        ld      a,(st_total + 2)
        call    fmt_size

; The speed in KB/s: pages * 256 / 1024 / (frames / 50) = pages * 25 /
; frames / 2. At most 9999, which keeps the line inside 31 columns.
        push    de
        ld      hl,(cur_page)
        ld      a,(cur_page + 2)
        ld      c,a
        call    mul5
        call    mul5
        push    hl
        pop     ix                      ; C:IX = pages * 25
        ld      hl,(FRAMES)
        ld      de,(st_start)
        or      a
        sbc     hl,de                   ; frames in this phase
        ex      de,hl
        pop     hl                      ; HL = end of the text
        ld      a,d
        or      e
        jr      z,.pad                  ; no frame yet: no speed
        push    hl
        call    div24_16                ; C:IX = pages * 25 / frames
        push    ix
        pop     hl
        srl     c
        rr      h
        rr      l
        ld      a,c
        or      a
        jr      nz,.clamp
        ld      de,10000                ; Fc=0 from or a
        sbc     hl,de
        add     hl,de                   ; Fc=1 if below 10000
        jr      c,.speed_ok
.clamp:
        ld      hl,9999
.speed_ok:
        pop     de
        ld      a,' '
        ld      (de),a
        inc     de
        ld      a,'('
        ld      (de),a
        inc     de
        call    fmt_dec
        ld      hl,msg_kb_s
        ld      bc,msg_kb_s_end - msg_kb_s
        ldir
        ex      de,hl

; HL = end of the text. Pad with spaces up to the length printed before.
.pad:
        ld      de,st_line
        or      a
        sbc     hl,de
        ld      c,l                     ; C = length
        add     hl,de
        ld      a,(st_len)
        ld      b,a                     ; B = length printed before
.space:
        ld      a,c
        cp      b
        jr      nc,.back
        ld      (hl),' '
        inc     hl
        inc     c
        jr      .space
.back:
        ld      a,c
        ld      (st_len),a
        ld      a,b                     ; back to the start of the line
        or      a
        jr      z,.print
.backspace:
        push    bc
        ld      a,8
        rst     $10
        pop     bc
        djnz    .backspace
.print:
        ld      hl,st_line
        ld      b,c
.char:
        ld      a,(hl)
        push    bc
        push    hl
        rst     $10
        pop     hl
        pop     bc
        inc     hl
        djnz    .char
        ret

; Write the size of A:HL pages to DE: whole KB below 1 MB, otherwise MB with
; one decimal and a trailing ".0" dropped. Rounded down. DE moves on.
fmt_size:
        ld      c,a
        ld      a,h
        and     $f0
        or      c
        jr      nz,.mb                  ; 4096 pages (1 MB) or more
        srl     h                       ; KB = pages / 4
        rr      l
        srl     h
        rr      l
        call    fmt_dec
        ld      a,'K'
        jr      .unit
.mb:
        push    de
        call    mul5
        add     hl,hl
        rl      c                       ; C:HL = pages * 10
        ld      l,h
        ld      h,c
        ld      b,4
.shift:
        srl     h
        rr      l
        djnz    .shift                  ; HL = MB * 10 = pages * 10 / 4096
        pop     de
        call    fmt_dec                 ; at least 2 digits
        dec     de
        ld      a,(de)                  ; the tenths digit
        cp      '0'
        jr      z,.whole                ; ".0" is dropped
        ex      de,hl
        ld      (hl),'.'
        inc     hl
        ld      (hl),a
        inc     hl
        ex      de,hl
.whole:
        ld      a,'M'
.unit:
        ld      (de),a
        inc     de
        ld      a,'B'
        ld      (de),a
        inc     de
        ret

; C:HL = C:HL * 5, 24 bits. Uses A, B and DE.
mul5:
        ld      d,h
        ld      e,l
        ld      b,c
        add     hl,hl
        rl      c
        add     hl,hl
        rl      c
        add     hl,de
        ld      a,c
        adc     a,b
        ld      c,a
        ret

; C:IX = C:IX / DE, 24 bits by 16. Returns HL = remainder. Uses A and B.
div24_16:
        ld      hl,0
        ld      b,24
.bit:
        add     ix,ix
        rl      c
        adc     hl,hl
        jr      c,.sub                  ; above 16 bits: at least DE
        sbc     hl,de                   ; Fc=0 here
        jr      nc,.one
        add     hl,de
        djnz    .bit
        ret
.sub:
        or      a
        sbc     hl,de
.one:
        inc     ix                      ; bit 0 is 0 after the shift
        djnz    .bit
        ret

; ***************************************************************************
; * Keyboard                                                                *
; ***************************************************************************

; Print "Press Y" and wait for a key. Y, and only Y, goes on; any other key
; stops before anything is written.
ask_yes:
        ld      hl,msg_press_y
        call    print_msg
        call    get_yes
        push    af
        ld      a,13
        rst     $10
        pop     af
        ld      hl,msg_stopped
        jp      nz,err_custom
        ld      a,$ff                   ; no scroll? prompt, and so no BREAK,
        ld      (SCR_CT),a              ; from here to the end of the write
        ret

; Wait until no key has been down for a while, so a key still held from
; before cannot answer, then wait for a key. Returns Z if Y is the only
; key down.
get_yes:
.release:
        ld      de,0                    ; 65536 reads in a row with no key
.quiet:
        xor     a
        in      a,($fe)                 ; all rows
        cpl
        and     $1f
        jr      nz,.release
        dec     de
        ld      a,d
        or      e
        jr      nz,.quiet
.press:
        xor     a
        in      a,($fe)
        cpl
        and     $1f
        jr      z,.press
        ld      de,4096                 ; let the other keys of a chord land
.settle:
        dec     de
        ld      a,d
        or      e
        jr      nz,.settle
        ld      bc,$fefe                ; row by row
.row:
        in      a,(c)
        cpl
        and     $1f
        ld      d,a
        ld      e,0                     ; keys expected down in this row
        ld      a,b
        cp      $df
        jr      nz,.compare
        ld      e,$10                   ; row $DF bit 4: Y
.compare:
        ld      a,d
        cp      e
        ret     nz
        rlc     b
        ld      a,b
        cp      $fe
        jr      nz,.row
        ret                             ; Z

; ***************************************************************************
; * Helpers                                                                 *
; ***************************************************************************

; A = NextReg number. Returns A = its value.
read_nextreg:
        ld      bc,NR_SELECT
        out     (c),a
        inc     b
        in      a,(c)
        ret

; Print the text at HL. It ends with a byte that has bit 7 set, or with 0.
print_msg:
        ld      a,(hl)
        or      a
        ret     z
        and     $7f
        rst     $10
        bit     7,(hl)
        ret     nz
        inc     hl
        jr      print_msg

; Print HL in decimal, with no leading zeros.
print_dec:
        ld      de,numbuf
        push    de
        call    fmt_dec
        xor     a
        ld      (de),a
        pop     hl
        jp      print_msg

; Write HL in decimal, with no leading zeros, to DE. DE moves on. Uses IX.
fmt_dec:
        push    de
        pop     ix
        ld      e,0                     ; 1 once a digit has been written
        ld      bc,-10000
        call    .digit
        ld      bc,-1000
        call    .digit
        ld      bc,-100
        call    .digit
        ld      bc,-10
        call    .digit
        ld      e,1
        ld      bc,-1
        call    .digit
        push    ix
        pop     de
        ret
.digit:
        ld      a,'0' - 1
.count:
        inc     a
        add     hl,bc
        jr      c,.count
        sbc     hl,bc                   ; undo the last step (Fc=0 here)
        cp      '0'
        jr      nz,.store
        inc     e
        dec     e
        ret     z                       ; leading zero
.store:
        ld      e,1
        ld      (ix + 0),a
        inc     ix
        ret

; Write the 3 bytes at idbuf to DE as "xx xx xx".
id_to_hex:
        ld      hl,idbuf
        ld      b,3
.byte:
        ld      a,(hl)
        call    hex_byte
        inc     hl
        inc     de                      ; skip the space
        djnz    .byte
        ret

; Write A to DE as 2 hex digits. DE moves on by 2.
hex_byte:
        push    af
        rrca
        rrca
        rrca
        rrca
        call    .nibble
        pop     af
.nibble:
        and     $0f
        add     a,'0'
        cp      '9' + 1
        jr      c,.store
        add     a,'A' - '9' - 1
.store:
        ld      (de),a
        inc     de
        ret

; Copy the next argument from the tail at HL to DE, null-terminated. An
; argument is a run of non-space characters, or text in double quotes.
; The tail ends at $00, $0d or ':' (outside quotes).
; Returns Fc=1 and HL after the argument, or Fc=0 if there is none.
get_arg:
        ld      b,0                     ; length
.skip:
        ld      a,(hl)
        call    is_end
        ret     z                       ; Fc=0
        inc     hl
        cp      ' '
        jr      z,.skip
        cp      '"'
        jr      z,.quoted
.plain:
        ld      (de),a
        inc     de
        inc     b
        jr      z,.too_long
        ld      a,(hl)
        call    is_end
        jr      z,.done
        cp      ' '
        jr      z,.done
        cp      '"'
        jr      z,.done
        inc     hl
        jr      .plain
.quoted:
        ld      a,(hl)
        or      a
        jr      z,.done
        cp      $0d
        jr      z,.done
        inc     hl
        cp      '"'
        jr      z,.done
        ld      (de),a
        inc     de
        inc     b
        jr      z,.too_long
        jr      .quoted
.done:
        xor     a
        ld      (de),a
        cp      b
        jr      z,.too_long             ; empty argument
        scf
        ret
.too_long:
        pop     af                      ; drop the return address
        jp      show_usage

; Z if A ends the argument tail.
is_end:
        or      a
        ret     z
        cp      $0d
        ret     z
        cp      ':'
        ret

; For the argument in argbuf: if it is "-x", return A = x in lower case;
; otherwise return A = 0. HL is kept.
check_option:
        ld      a,(argbuf)
        cp      '-'
        jr      nz,.not_option
        ld      a,(argbuf + 2)
        or      a
        jr      nz,.not_option          ; longer than 2 characters
        ld      a,(argbuf + 1)
        or      $20
        ret
.not_option:
        xor     a
        ret

; ***************************************************************************
; * Shared variables and messages                                           *
; ***************************************************************************

saved_sp:       dw      0
saved_speed:    db      0
machine_type:   db      0
handle:         db      $ff
xfer_dest:      dw      0
idbuf:          ds      3
cmdbuf:         ds      5               ; command and address bytes
addr4b:         db      0               ; 1: 4 address bytes
incomplete:     db      0               ; 1 once the erase has started
skip_verify:    db      0               ; 1: write_flash does not read back
first_page:     ds      3               ; first page of the write range
end_page:       ds      3               ; first page after the write range
abs_page:       ds      3
erase_end:      ds      3               ; cur_page after the last erase
file_pages:     ds      3
cur_page:       ds      3               ; page in the range, from 0: pages done
page_ptr:       dw      0
chunk_left:     dw      0
count:          db      0
poll_high:      db      0
status:         db      0
statbuf:        ds      11
numbuf:         ds      6               ; print_dec: up to 5 digits and 0

st_open:        db      0               ; 1 while a status line is open
st_name:        dw      0               ; phase name
st_total:       ds      3               ; pages in the phase
st_start:       dw      0               ; FRAMES when the phase started
st_len:         db      0               ; characters printed on the line
st_line:        ds      32

msg_not_next:   db      "Not a ZX Spectrum Nex", 't' | $80
msg_bad_board:  db      "Unknown board I", 'D' | $80
msg_bad_type:   db      "Unknown machine typ", 'e' | $80
msg_id:         db      "Flash ID "
msg_id_hex:     db      "xx xx xx", 13, 0
msg_read:       db      "Read", 0
msg_erase:      db      "Erase", 0
msg_write:      db      "Write", 0
msg_verify:     db      "Verify", 0
msg_kb_s:       db      "KB/s)"
msg_kb_s_end:
msg_incomplete: db      " is now incomplete", 13, 0
msg_press_y:    db      "Press Y to write it. Any other", 13
        db      "key stops.", 0

msg_no_flash:   db      "No flash foun", 'd' | $80
msg_timeout:    db      "Flash timeou", 't' | $80
msg_changed:    db      "File size change", 'd' | $80
msg_verify_fail: db     "Verify faile", 'd' | $80
msg_stopped:    db      "Stopped, nothing writte", 'n' | $80
