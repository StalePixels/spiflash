; ***************************************************************************
; * SPIFLASH: back up the FPGA configuration flash of a ZX Spectrum Next    *
; ***************************************************************************
;
; The backup (-b) only sends read commands to the flash: 0x9F (JEDEC Read
; ID), 0x03 (READ, 24-bit address) and 0x13 (READ4B, 32-bit address).
;
; The write-enable, erase and program commands are sent only by -w, which
; writes a file into the flash from address 0, through write_flash in
; common.asm. -w is undocumented on purpose, see write_back.
;
; Usage: .SPIFLASH -b FILE
;        .SPIFLASH -h

        DEVICE  NOSLOT64K

        include "defs.asm"

; f_open mode: write access, create a new file, fail if it exists.
MODE_CREATE_NEW equ     $02 | $04

; JEDEC capacity byte n means 2^n bytes.
CAP_MIN         equ     $10             ; 64 KB

; The verify failure of -w reports the flash address as 4 bytes.
BAD_HEX_BYTES   equ     4

; One chunk is read from the flash, then written to the file.
CHUNK_PAGES     equ     16              ; 256-byte pages per chunk
CHUNK_SIZE      equ     CHUNK_PAGES * 256

; Fixed buffers at the top of the 8K dot command area. Not part of the file.
fname           equ     $2f00           ; 256 bytes, filename argument
argbuf          equ     fname
pagebuf         equ     fname           ; -w: flash page read back, once
                                        ; the file is open
buffer          equ     $3000           ; CHUNK_SIZE bytes, flash or file data

        org     $2000

; ***************************************************************************
; * Entry: HL = argument tail (0 if none)                                   *
; ***************************************************************************

start:
        call    save_state

        ld      a,h
        or      l
        jp      z,show_usage
        ld      de,fname
        call    get_arg
        jp      nc,show_usage
        call    check_option
        cp      'h'
        jp      z,show_usage
        cp      'w'                     ; undocumented on purpose, see
        jr      z,.mode_ok              ; write_back
        cp      'b'
        jp      nz,show_usage
.mode_ok:
        ld      (mode),a
        ld      de,fname
        call    get_arg                 ; filename
        jp      nc,show_usage
        push    hl
        ld      de,buffer               ; any further argument is an error
        call    get_arg
        pop     hl
        jp      c,show_usage

; ---------------------------------------------------------------------------
; Check the machine.
; ---------------------------------------------------------------------------

        ld      a,NR_MACHINE_ID
        call    read_nextreg
        ld      (machine_id),a
        and     $0f
        cp      MACHINE_ID_NEXT
        ld      hl,msg_not_next
        jp      nz,err_custom

        call    check_machine_type
        call    go_turbo

        ld      a,(mode)
        cp      'w'
        jp      z,write_back

; ---------------------------------------------------------------------------
; Find the flash size: JEDEC ID first, board ID only on a Next with no answer.
; ---------------------------------------------------------------------------

        call    identify
        jr      nz,.sized

        ld      a,(machine_id)
        cp      MACHINE_ID_NEXT
        ld      hl,msg_no_flash
        jp      nz,err_custom
        ld      a,NR_BOARD_ID           ; nextreg.txt, NextReg 0x0F
        call    read_nextreg
        and     $0f
        ld      b,CAP_16MB              ; 0, 1 = Issue 2, 3: W25Q128JV, 16 MB
        cp      2
        jr      c,.board_ok
        ld      b,CAP_32MB              ; 2, 3 = Issue 4, 5: MX25L25645G, 32 MB
        cp      4
        jr      c,.board_ok
        ld      hl,msg_bad_board
        jp      err_custom
.board_ok:
        add     a,'0'
        ld      (msg_board_digit),a
        ld      a,b
        ld      (capacity),a
        ld      hl,msg_board
        call    print_msg

; The read command, and the end of the chip as flash address bits 31-16:
; 2^n bytes end at 1 << (n - 16).
.sized:
        ld      a,(capacity)
        cp      CAP_32MB
        ld      a,FLASH_READ4B
        ld      b,1
        jr      z,.cmd_ok
        ld      a,FLASH_READ
        ld      b,0
.cmd_ok:
        ld      (read_cmd),a
        ld      a,b
        ld      (addr4b),a
        ld      a,(capacity)
        sub     16
        ld      hl,1
        jr      z,.end_ok
        ld      b,a
.shift:
        add     hl,hl
        djnz    .shift
.end_ok:
        ld      (end_high),hl

; ---------------------------------------------------------------------------
; Create the file and copy the flash into it, one chunk at a time.
; ---------------------------------------------------------------------------

        ld      a,'*'
        ld      hl,fname
        ld      b,MODE_CREATE_NEW
        ESX     F_OPEN
        jp      c,err_esx
        ld      (handle),a

.chunk:
        call    read_flash_chunk

        ld      a,(handle)
        ld      hl,buffer
        ld      bc,CHUNK_SIZE
        ESX     F_WRITE
        jp      c,err_esx
        ld      a,c
        or      a
        jr      nz,.short
        ld      a,b
        cp      CHUNK_SIZE / 256
        jr      nz,.short

        ld      hl,(page)               ; next chunk
        ld      de,CHUNK_PAGES
        add     hl,de
        ld      (page),hl
        jr      nc,.no_carry
        ld      a,(page_top)
        inc     a
        ld      (page_top),a
.no_carry:
        ld      a,l                     ; one mark per 512K (0x800 pages)
        or      a
        jr      nz,.no_mark
        ld      a,h
        and     $07
        jr      nz,.no_mark
        ld      a,'.'
        rst     $10
.no_mark:
        ld      hl,(page + 1)           ; flash address bits 31-16
        ld      de,(end_high)
        or      a
        sbc     hl,de
        jr      nz,.chunk

        ld      a,(handle)
        ld      hl,handle
        ld      (hl),$ff
        ESX     F_CLOSE
        jp      c,err_esx

        ld      a,13
        rst     $10
        ld      a,(capacity)            ; size in KB = 1 << (n - 10)
        sub     10
        ld      b,a
        ld      hl,1
.kb:
        add     hl,hl
        djnz    .kb
        call    print_dec
        ld      hl,msg_written
        call    print_msg
        and     a                       ; Fc=0, success
        jp      exit

.short:
        ld      hl,msg_short
        jp      err_custom

; ***************************************************************************
; * -w FILE: write FILE into the flash from address 0                       *
; ***************************************************************************
;
; -w is undocumented on purpose: it is not in the usage text, the README or
; anywhere else outside this source. It writes the whole file from flash
; address 0 and knows nothing about Next slots, so a full backup written
; back restores the whole chip, slot 0 included.
;
; The order keeps the SPI bus untouched until the last gate: the file
; checks, then the one confirm, then the JEDEC ID, then the erase, write
; and verify. The chip must identify itself: there is no board ID fallback
; here, so nothing is ever written to a chip that did not answer.

write_back:
        ld      a,'*'
        ld      hl,fname
        ld      b,MODE_READ
        ESX     F_OPEN
        jp      c,err_esx
        ld      (handle),a

        call    get_file_pages
        ld      b,a
        or      h
        or      l
        ld      hl,msg_empty
        jp      z,err_custom
        ld      a,b                     ; no chip this tool knows is larger
        ld      hl,msg_too_big          ; than 32 MB (0x020000 pages); the
        cp      2                       ; chip's own size is checked once it
        jr      c,.fits                 ; has answered
        jp      nz,err_custom
        ld      a,(file_pages + 1)
        ld      b,a
        ld      a,(file_pages)
        or      b
        jp      nz,err_custom
.fits:

        ld      hl,msg_will_write
        call    print_msg
        call    print_file_kb
        ld      hl,msg_from_zero
        call    print_msg
        call    ask_yes

        call    identify
        ld      hl,msg_no_flash
        jp      z,err_custom

        ld      a,(capacity)            ; the chip has 2^(n - 8) pages
        sub     8
        ld      b,a
        xor     a
        ld      hl,1
.chip_pages:
        add     hl,hl
        rla
        djnz    .chip_pages
        ld      de,(file_pages)         ; chip pages - file pages
        or      a
        sbc     hl,de
        ld      hl,file_pages + 2
        sbc     a,(hl)
        ld      hl,msg_too_big
        jp      c,err_custom

        ld      a,(capacity)            ; 4-byte addresses above 16 MB
        cp      CAP_32MB
        ld      a,0
        jr      nz,.addr_ok
        inc     a
.addr_ok:
        ld      (addr4b),a

; The write range starts at page 0 and ends at the file's end, rounded up
; to a 32K block. The erase clears the whole of the last block, so the
; flash bytes after the end of the file, up to the next 32K boundary, are
; erased too.
        call    blocks_end
        ld      (end_page),hl
        ld      (end_page + 2),a

        call    write_flash
        call    write_done

        call    print_file_kb
        ld      hl,msg_written
        call    print_msg
        and     a                       ; Fc=0, success
        jp      exit

; On every exit: report a flash left incomplete by -w, close the file and
; restore the CPU speed.
cleanup         equ     cleanup_write

; Print the file size in KB, rounded up: (file_pages + 3) / 4. The file is
; at most 32 MB here, so the result fits in 16 bits.
print_file_kb:
        ld      hl,(file_pages)
        ld      a,(file_pages + 2)
        ld      de,3
        add     hl,de
        adc     a,0                     ; Fc=0
        rra
        rr      h
        rr      l
        rra
        rr      h
        rr      l
        jp      print_dec

; Print "Flash", for the messages of write_flash.
print_target:
        ld      hl,msg_flash
        jp      print_msg

; Read the JEDEC ID. Returns Z if no chip answered. Otherwise checks the
; capacity byte, prints the ID, sets capacity and returns NZ. A capacity
; outside 64 KB to 32 MB stops with "Unknown flash" and the ID.
identify:
        call    read_jedec
        ret     z
        ld      de,msg_id_hex
        call    id_to_hex
        ld      a,(idbuf + 2)
        cp      CAP_MIN
        jr      c,.unknown
        cp      CAP_32MB + 1
        jr      nc,.unknown
        ld      (capacity),a
        ld      hl,msg_id
        call    print_msg
        or      1                       ; NZ
        ret
.unknown:
        ld      de,msg_unknown_hex
        call    id_to_hex
        ld      hl,msg_unknown_hex + 7
        set     7,(hl)
        ld      hl,msg_unknown
        jp      err_custom

; ***************************************************************************
; * Flash access                                                            *
; ***************************************************************************

; Read one chunk: CHUNK_SIZE bytes from flash address (page_top:page) * 256
; into buffer.
read_flash_chunk:
        ld      hl,cmdbuf               ; build the read command
        ld      a,(read_cmd)
        ld      (hl),a
        inc     hl
        ld      b,4                     ; command + 3 address bytes
        ld      a,(addr4b)
        or      a
        jr      z,.addr24
        ld      a,(page_top)            ; A31-A24
        ld      (hl),a
        inc     hl
        inc     b
.addr24:
        ld      de,(page)
        ld      (hl),d                  ; A23-A16
        inc     hl
        ld      (hl),e                  ; A15-A8
        inc     hl
        ld      (hl),0                  ; A7-A0
        ld      hl,buffer
        ld      (xfer_dest),hl
        ld      d,0                     ; 256 bytes
        ld      e,CHUNK_PAGES
        jp      spi_xfer

        include "common.asm"

; ***************************************************************************
; * Variables                                                               *
; ***************************************************************************

machine_id:     db      0
mode:           db      0               ; the option: 'b' or 'w'
capacity:       db      0               ; JEDEC capacity byte: 2^n bytes
read_cmd:       db      0
end_high:       dw      0               ; flash address bits 31-16 at the end
page:           dw      0               ; flash address bits 23-8
page_top:       db      0               ; flash address bits 31-24

; ***************************************************************************
; * Messages                                                                *
; ***************************************************************************

msg_usage:
        db      "SPIFLASH: back up the FPGA flash", 13
        db      13
        db      ".SPIFLASH -b FILE", 13
        db      "  -b FILE  write the whole flash", 13
        db      "           to a new FILE", 13
        db      "  -h       show this help", 13, 0

msg_board:      db      "No flash ID, board ID "
msg_board_digit: db     "0 used", 13, 0
msg_written:    db      " KB written", 13, 0
msg_will_write: db      "Writes ", 0
msg_from_zero:  db      " KB to the flash,", 13
        db      "from flash address 0.", 13, 0
msg_flash:      db      "Flash", 0
msg_bad_at:     db      " differs at "
msg_bad_hex:    db      "xxxxxxxx", 13, 0

msg_short:      db      "Write incomplet", 'e' | $80
msg_empty:      db      "File is empt", 'y' | $80
msg_too_big:    db      "File too big for flas", 'h' | $80
msg_guard:      db      "Address outside fil", 'e' | $80
msg_unknown:    db      "Unknown flash "
msg_unknown_hex: db     "xx xx xx"      ; bit 7 set on the last at run time

code_end:
        ASSERT  code_end <= fname, Code overlaps the filename buffer
        ASSERT  buffer + CHUNK_SIZE <= $4000, Buffer overflows the dot command area
        ASSERT  page_top == page + 2, page_top must follow page
