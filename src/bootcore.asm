; ***************************************************************************
; * BOOTCORE: write an FPGA core to a flash slot of a ZX Spectrum Next,     *
; * then start it                                                           *
; ***************************************************************************
;
; The flash write sequence is the one the NextZXOS firmware uses (flashw.c):
;   each 32K block:  0x06 write enable, 0x52/0x5C block erase, poll 0x05
;                    until bit 0 clears, 0x04 write disable
;   each 256 bytes:  0x06, 0x02/0x12 page program, poll 0x05, 0x04
; The second command of each pair takes a 4-byte address; it is used when
; the chip is larger than 16 MB.
;
; Every erase, program and read address comes from slot_cmd, which refuses
; any address outside the chosen slot.
;
; The core starts with NextReg 0x10 = 0x80 | slot in config mode, as the
; firmware does (cores.c), and only after the whole write reads back equal
; to the file.
;
; Settings come from C:/sys/bootcore.cfg, an INI file of key=value lines.
; default_slot=N is the slot to use when the command line has no -s.
;
; Usage: .bootcore [-s N] [PATH]
;        .bootcore -h

        DEVICE  NOSLOT64K

        include "defs.asm"

; f_open mode: read access, open an existing file.
MODE_READ       equ     $01

; Flash commands.
FLASH_WREN      equ     $06
FLASH_WRDI      equ     $04
FLASH_STATUS    equ     $05
FLASH_READ      equ     $03
FLASH_READ4B    equ     $13
FLASH_ERASE32   equ     $52
FLASH_ERASE32_4B equ    $5c
FLASH_PROG      equ     $02
FLASH_PROG4B    equ     $12

; JEDEC capacity byte n means 2^n bytes.
CAP_16MB        equ     $18
CAP_32MB        equ     $19

PAGES_PER_BLOCK equ     128             ; 256-byte pages in a 32K erase block
RESERVED_SLOTS  equ     8               ; slots 0-7 belong to the system

; Status polls before a busy flash counts as failed, in units of 65536.
; One poll takes about 10 microseconds at 28 MHz, so this is about 20 s,
; well above the longest erase time in either chip's data sheet.
POLL_LIMIT      equ     32

; Xilinx .bit header limits (cores.c, parseBitstream).
MAX_BIT_NAME    equ     80
MAX_DATE        equ     11
MAX_TIME        equ     9
MAX_PART        equ     64              ; keeps the whole header in 256 bytes

; BASIC system variable: lines left before the scroll? prompt.
SCR_CT          equ     $5c8c

; One chunk is read from the file, then written to the flash page by page.
CHUNK_SIZE      equ     2048

; Lines in the settings file longer than this are ignored.
LINE_MAX        equ     254

; Fixed buffers at the top of the 8K dot command area. Not part of the file.
fname           equ     $3600           ; 256 bytes, path of the core file
argbuf          equ     $3700           ; 256 bytes, one argument
pagebuf         equ     argbuf          ; 256 bytes, flash page read back
linebuf         equ     argbuf          ; 256 bytes, settings file line
buffer          equ     $3800           ; CHUNK_SIZE bytes, file data

        org     $2000

; ***************************************************************************
; * Entry: HL = argument tail (0 if none)                                   *
; ***************************************************************************

start:
        call    save_state
        xor     a
        ld      (fname),a

        ld      a,h
        or      l
        jp      z,show_usage
        push    hl
        call    read_cfg
        pop     hl

.next_arg:
        ld      de,argbuf
        call    get_arg
        jp      nc,.args_done
        ld      a,(argbuf)
        cp      '-'
        jr      z,.option
        ld      a,(fname)               ; only one path
        or      a
        jp      nz,show_usage
        push    hl
        ld      hl,argbuf
        ld      de,fname
        ld      bc,256
        ldir
        pop     hl
        jr      .next_arg

.option:
        call    check_option
        cp      'h'
        jp      z,show_usage
        cp      'd'
        jr      z,.danger
        cp      's'
        jr      nz,.dx
        ld      de,argbuf
        call    get_arg                 ; slot number
        jp      nc,show_usage
        push    hl
        ld      hl,argbuf
        call    parse_dec
        pop     hl
        jp      nc,show_usage
        ld      (slot),a
        ld      a,1
        ld      (have_slot),a
        jr      .next_arg

; -d and -dx are undocumented on purpose: not in the usage text, the README
; or anywhere else. Without the settings they need, each one takes the
; same path as an unknown switch.
;   -d   slots 2-7, needs stupid=yes-i-am
;   -dx  slots 0-7, needs stupid=yes-i-am and extra_stupid=yes-i-am
.danger:
        ld      a,(cfg_stupid)
        or      a
        jr      z,.unknown
        ld      b,DANGER
        jr      .set_danger
.dx:
        ld      a,(argbuf + 1)
        or      $20
        cp      'd'
        jr      nz,.unknown
        ld      a,(argbuf + 2)
        or      $20
        cp      'x'
        jr      nz,.unknown
        ld      a,(argbuf + 3)
        or      a
        jr      nz,.unknown
        ld      a,(cfg_stupid)
        ld      b,a
        ld      a,(cfg_extra)
        and     b
        jr      z,.unknown
        ld      b,DANGER_EXTRA
.set_danger:
        ld      a,(danger)              ; the higher of -d and -dx
        cp      b
        jp      nc,.next_arg
        ld      a,b
        ld      (danger),a
        jp      .next_arg

.unknown:
        jp      show_usage

.args_done:

; ---------------------------------------------------------------------------
; Check the machine and the board.
; ---------------------------------------------------------------------------

        ld      a,NR_MACHINE_ID
        call    read_nextreg
        cp      MACHINE_ID_NEXT         ; a real Next only: other machines
        ld      hl,msg_not_next         ; have an unknown slot layout
        jp      nz,err_custom

        call    check_machine_type

        ld      a,NR_BOARD_ID           ; nextreg.txt, NextReg 0x0F
        call    read_nextreg
        and     $0f
        ld      hl,board_ks1
        cp      2
        jr      c,.board_ok             ; 0, 1 = Issue 2, 3
        ld      hl,board_ks2
        jr      z,.board_ok             ; 2 = Issue 4
        ld      hl,board_ks3
        cp      3
        jr      z,.board_ok             ; 3 = Issue 5
        ld      hl,msg_bad_board
        jp      err_custom
.board_ok:
        ld      de,board
        ld      bc,BOARD_SIZE
        ldir

        call    go_turbo

; ---------------------------------------------------------------------------
; Check the slot and work out where it is.
; ---------------------------------------------------------------------------

        ld      a,(have_slot)
        or      a
        jr      nz,.slot_given
        ld      a,(cfg_default_state)   ; no -s: default_slot, if it is set
        or      a
        jr      nz,.has_default
        ld      hl,msg_no_slot_hint
        call    print_msg
        ld      hl,msg_no_slot
        jp      err_custom
.has_default:
        cp      CFG_BAD
        ld      hl,msg_bad_default
        jp      z,err_custom
        ld      a,(cfg_default)
        ld      (slot),a
.slot_given:
        ld      a,(slot)
        call    check_slot
        call    slot_geometry

; ---------------------------------------------------------------------------
; Find and open the core file, and check it before anything is written.
; ---------------------------------------------------------------------------

        call    resolve_path

        ld      a,'*'
        ld      hl,fname
        ld      b,MODE_READ
        ESX     F_OPEN
        jp      c,err_esx
        ld      (handle),a

        ld      hl,buffer               ; the header
        ld      bc,256
        ESX     F_READ
        jp      c,err_esx
        ld      a,b
        dec     a
        or      c
        ld      hl,msg_bad_header
        jp      nz,err_custom           ; shorter than 256 bytes
        call    check_header
        ld      hl,msg_bad_header
        jp      nz,err_custom
        call    check_part
        call    check_size

        ld      hl,msg_slot
        call    print_msg
        call    print_slot
        ld      a,':'
        rst     $10
        ld      a,' '
        rst     $10
        ld      hl,fname
        call    print_msg
        ld      a,13
        rst     $10

        ld      a,(slot)                ; slots 0-7: undocumented, see -d
        cp      RESERVED_SLOTS
        jr      nc,.no_confirm
        ld      hl,msg_dangerous
        call    confirm
        ld      a,(slot)
        cp      2
        jr      nc,.no_confirm
        ld      hl,msg_extra_dangerous
        call    confirm
.no_confirm:

; ---------------------------------------------------------------------------
; Check the flash chip: it must identify itself and match the board.
; ---------------------------------------------------------------------------

        call    read_jedec
        ld      hl,msg_no_flash
        jp      z,err_custom
        ld      de,msg_id_hex
        call    id_to_hex
        ld      hl,msg_id
        call    print_msg
        ld      a,(idbuf + 2)
        ld      hl,capacity
        cp      (hl)
        ld      hl,msg_flash_size
        jp      nz,err_custom
        sub     CAP_16MB                ; 4-byte addresses above 16 MB
        ld      (addr4b),a

        ld      a,$ff                   ; no scroll? prompt from here on
        ld      (SCR_CT),a

; ---------------------------------------------------------------------------
; Erase the 32K blocks the file needs. From here on, an error leaves the
; slot incomplete.
; ---------------------------------------------------------------------------

        ld      a,1
        ld      (incomplete),a

        ld      hl,msg_erase
        call    print_msg
        ld      hl,(file_pages)         ; blocks = pages / 128, rounded up
        ld      de,PAGES_PER_BLOCK - 1
        add     hl,de
        ld      a,l
        rla
        ld      a,h
        rla
        ld      (count),a
        ld      hl,0
        ld      (cur_page),hl
.erase:
        ld      a,FLASH_WREN
        call    flash_cmd
        ld      de,(cur_page)
        ld      bc,(FLASH_ERASE32_4B << 8) | FLASH_ERASE32
        call    slot_cmd
        ld      de,0                    ; no data
        call    spi_xfer
        call    wait_ready
        ld      a,FLASH_WRDI
        call    flash_cmd
        ld      hl,(cur_page)
        ld      de,PAGES_PER_BLOCK
        add     hl,de
        ld      (cur_page),hl
        call    progress
        ld      hl,count
        dec     (hl)
        jr      nz,.erase
        ld      a,13
        rst     $10

; ---------------------------------------------------------------------------
; Program the file, header included, from the start of the slot.
; ---------------------------------------------------------------------------

        ld      hl,msg_write
        call    print_msg
        call    rewind
        ld      hl,0
        ld      (cur_page),hl
.wchunk:
        call    read_chunk
        jr      z,.wdone
        ld      (page_ptr),hl
.wpage:
        ld      a,FLASH_WREN
        call    flash_cmd
        ld      de,(cur_page)
        ld      bc,(FLASH_PROG4B << 8) | FLASH_PROG
        call    slot_cmd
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
        ld      a,13
        rst     $10

; ---------------------------------------------------------------------------
; Read the slot back and compare it with the file.
; ---------------------------------------------------------------------------

        ld      hl,msg_verify
        call    print_msg
        call    rewind
        ld      hl,0
        ld      (cur_page),hl
.vchunk:
        call    read_chunk
        jr      z,.vdone
        ld      (page_ptr),hl
.vpage:
        ld      de,(cur_page)
        ld      bc,(FLASH_READ4B << 8) | FLASH_READ
        call    slot_cmd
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
        jr      nz,.mismatch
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

.mismatch:
        ld      de,msg_bad_hex          ; offset = cur_page * 256 + C
        ld      a,(cur_page + 1)
        call    hex_byte
        ld      a,(cur_page)
        call    hex_byte
        ld      a,c
        call    hex_byte
        ld      a,13
        rst     $10
        ld      hl,msg_slot
        call    print_msg
        call    print_slot
        ld      hl,msg_bad_at
        call    print_msg
        ld      hl,msg_verify_fail
        jp      err_custom

.vdone:
        call    check_all_pages
        ld      a,13
        rst     $10

; ---------------------------------------------------------------------------
; The slot holds the file. Start it.
; ---------------------------------------------------------------------------

        ld      a,(handle)
        ld      hl,handle
        ld      (hl),$ff
        ESX     F_CLOSE
        xor     a
        ld      (incomplete),a

        ld      hl,msg_start
        call    print_msg
        call    print_slot

        di
        nextreg NR_MACHINE_TYPE,CONFIG_MODE_ON
        ld      a,(slot)
        or      $80
        nextreg NR_CORE_BOOT,a          ; the FPGA reloads from the slot
.wait:
        jr      .wait

; ***************************************************************************
; * Exits                                                                   *
; ***************************************************************************

; On every exit: report a slot left incomplete, close the file and restore
; the CPU speed. The flag is cleared first, so an error while printing the
; report cannot print it again.
cleanup:
        ld      a,(incomplete)
        or      a
        jp      z,close_and_restore
        xor     a
        ld      (incomplete),a
        ld      a,13
        rst     $10
        ld      hl,msg_slot
        call    print_msg
        call    print_slot
        ld      hl,msg_incomplete
        call    print_msg
        jp      close_and_restore

; ***************************************************************************
; * Checks                                                                  *
; ***************************************************************************

; A = slot. Slots 8 up to the board's last slot are allowed. Slots 0-7
; need -d or -dx (undocumented on purpose), and a slot given with -s:
; default_slot is always held to 8 and up.
;   -d   slots 2-7
;   -dx  slots 0-7
check_slot:
        ld      b,a
        ld      a,(last_slot)
        cp      b
        jr      c,slot_range_error
        ld      a,b
        cp      RESERVED_SLOTS
        ret     nc
        ld      a,(have_slot)
        or      a
        jr      z,slot_range_error
        ld      a,(danger)
        ld      c,a
        ld      a,b
        cp      2
        ld      a,c
        jr      c,.system
        or      a                       ; 2-7: -d or -dx
        ret     nz
        jr      slot_range_error
.system:
        cp      DANGER_EXTRA            ; 0, 1: -dx
        ret     z
        ; fall through

slot_range_error:
        ld      hl,msg_range
        call    print_msg
        ld      a,(last_slot)
        ld      l,a
        ld      h,0
        call    print_dec
        ld      a,13
        rst     $10
        ld      hl,msg_bad_slot
        ld      a,(have_slot)
        or      a
        jp      nz,err_custom
        ld      hl,msg_default_range
        jp      err_custom

; Work out first_page, slot_pages and end_page for the slot. Slot 0 is one
; block shorter: the firmware never writes the last block of slot 0
; (flashw.c, writeCore).
slot_geometry:
        ld      hl,0
        ld      c,0                     ; C:HL = slot * pages_per_slot
        ld      de,(pages_per_slot)
        ld      a,(slot)
        or      a
        jr      z,.first
        ld      b,a
.mul:
        add     hl,de
        jr      nc,.no_carry
        inc     c
.no_carry:
        djnz    .mul
.first:
        ld      (first_page),hl
        ld      a,c
        ld      (first_page + 2),a

        ld      hl,(pages_per_slot)
        ld      a,(slot)
        or      a
        jr      nz,.size
        ld      de,-PAGES_PER_BLOCK
        add     hl,de
.size:
        ld      (slot_pages),hl
        ld      de,(first_page)
        add     hl,de
        ld      (end_page),hl
        ld      a,(first_page + 2)
        adc     a,0
        ld      (end_page + 2),a
        ret

; Make fname the path of the core file:
;   empty               core.bit in the current directory
;   ends in / or :      core.bit in that directory
;   names a directory   core.bit in that directory
;   anything else       that file
resolve_path:
        ld      hl,fname
        ld      b,0                     ; length
.len:
        ld      a,(hl)
        or      a
        jr      z,.end
        inc     hl
        inc     b
        jr      .len
.end:
        ld      a,b
        cp      256 - 10                ; room for "/core.bit" and the 0
        ld      hl,msg_long_path
        jp      nc,err_custom
        ld      e,b
        ld      d,0
        ld      hl,fname
        add     hl,de                   ; HL = the 0 at the end
        or      a
        jr      z,.add_name
        dec     hl
        ld      a,(hl)
        inc     hl
        cp      '/'
        jr      z,.add_name
        cp      ':'
        jr      z,.add_name

        push    hl                      ; F_STAT fails on a directory, so
        ld      a,'*'                   ; try to open it as one
        ld      hl,fname
        ld      bc,0                    ; short names, no sorting
        ESX     F_OPENDIR
        pop     hl
        ret     c                       ; not a directory: a file
        push    hl
        ESX     F_CLOSE
        pop     hl
        ld      (hl),'/'
        inc     hl
.add_name:
        ex      de,hl
        ld      hl,core_bit
        ld      bc,core_bit_end - core_bit
        ldir
        ret

; Check the Xilinx .bit header in buffer, as parseBitstream in the
; firmware's cores.c does. Returns Z if it is good, and part_field and
; part_len for the b field (the part name).
check_header:
        ld      hl,buffer
        ld      a,(hl)                  ; 00 09
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      $09
        ret     nz
        ld      hl,buffer + 11          ; 00 01 'a'
        ld      a,(hl)
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      $01
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      'a'
        ret     nz
        inc     hl                      ; a: design name length
        ld      a,(hl)
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      MAX_BIT_NAME + 1
        jr      nc,.bad
        inc     hl
        ld      e,a
        ld      d,0
        add     hl,de
        ld      a,(hl)                  ; b: part name
        cp      'b'
        ret     nz
        inc     hl
        ld      a,(hl)
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      MAX_PART + 1
        jr      nc,.bad
        ld      (part_len),a
        inc     hl
        ld      (part_field),hl
        ld      e,a
        add     hl,de
        ld      a,(hl)                  ; c: date
        cp      'c'
        ret     nz
        inc     hl
        ld      a,(hl)
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      MAX_DATE
        ret     nz
        ld      de,14 - 2               ; d follows 14 bytes after c
        add     hl,de
        ld      a,(hl)                  ; d: time
        cp      'd'
        ret     nz
        inc     hl
        ld      a,(hl)
        or      a
        ret     nz
        inc     hl
        ld      a,(hl)
        cp      MAX_TIME
        ret
.bad:
        or      $ff                     ; NZ
        ret

; The part name in the header must start with the board's part.
check_part:
        ld      hl,(part_field)
        ld      de,(part_name)
        ld      a,(part_len)
        ld      b,a
.next:
        ld      a,(de)
        or      a
        ret     z                       ; all of the board's part matched
        inc     b
        dec     b
        jr      z,.wrong
        cp      (hl)
        jr      nz,.wrong
        inc     hl
        inc     de
        dec     b
        jr      .next
.wrong:
        ld      hl,msg_core_for
        call    print_msg
        ld      hl,(part_field)         ; printable characters only
        ld      a,(part_len)
        ld      b,a
.show:
        inc     b
        dec     b
        jr      z,.shown
        ld      a,(hl)
        or      a
        jr      z,.shown
        cp      ' '
        jr      c,.shown
        cp      $7f
        jr      nc,.shown
        push    bc
        push    hl
        rst     $10
        pop     hl
        pop     bc
        inc     hl
        dec     b
        jr      .show
.shown:
        ld      a,13
        rst     $10
        ld      hl,msg_board_needs
        call    print_msg
        ld      hl,(part_name)
        call    print_msg
        ld      a,13
        rst     $10
        ld      hl,msg_wrong_part
        jp      err_custom

; The file must fit in the slot. Sets file_pages: the size in 256-byte
; pages, rounded up.
check_size:
        ld      a,(handle)
        ld      hl,statbuf
        ESX     F_FSTAT
        jp      c,err_esx
        ld      a,(statbuf + 10)        ; size bits 31-24
        or      a
        jr      nz,.too_big
        ld      hl,(statbuf + 8)        ; size bits 23-8
        ld      a,(statbuf + 7)
        or      a
        jr      z,.whole
        inc     hl
        ld      a,h
        or      l
        jr      z,.too_big
.whole:
        ld      (file_pages),hl
        ex      de,hl
        ld      hl,(slot_pages)
        or      a
        sbc     hl,de
        ret     nc
.too_big:
        ld      hl,msg_too_big
        jp      err_custom

; ***************************************************************************
; * Confirms for slots 0-7 (undocumented on purpose, see -d)                *
; ***************************************************************************

; Print the title at HL and what the slot holds, then wait for a key. Y, and
; only Y, goes on; any other key stops before anything is written.
confirm:
        ld      a,13
        rst     $10
        call    print_msg
        ld      hl,msg_slot
        call    print_msg
        call    print_slot
        ld      a,(slot)
        ld      hl,msg_slot0
        or      a
        jr      z,.what
        ld      hl,msg_slot1
        dec     a
        jr      z,.what
        ld      hl,msg_slot_sys
.what:
        call    print_msg
        ld      hl,msg_press_y
        call    print_msg
        call    get_yes
        push    af
        ld      a,13
        rst     $10
        pop     af
        ld      hl,msg_stopped
        jp      nz,err_custom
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
; * Settings file                                                           *
; ***************************************************************************

; Read C:/sys/bootcore.cfg, if it is there. Each line is key=value, with
; spaces allowed around the =. Blank lines, lines that start with ; or #,
; [section] lines, unknown keys and over-long lines are ignored. Keys and
; values are case-sensitive.
read_cfg:
        ld      a,'*'
        ld      hl,cfg_path
        ld      b,MODE_READ
        ESX     F_OPEN
        ret     c                       ; no file: no settings
        ld      (handle),a
        xor     a
        ld      (line_len),a
.chunk:
        ld      a,(handle)
        ld      hl,buffer
        ld      bc,CHUNK_SIZE
        ESX     F_READ
        jr      c,.end                  ; a read error ends the file
        ld      a,b
        or      c
        jr      z,.end
        ld      hl,buffer
.byte:
        ld      a,(hl)
        inc     hl
        push    bc
        push    hl
        call    cfg_char
        pop     hl
        pop     bc
        dec     bc
        ld      a,b
        or      c
        jr      nz,.byte
        jr      .chunk
.end:
        ld      a,10                    ; ends a last line with no newline
        call    cfg_char
        ld      a,(handle)
        ld      hl,handle
        ld      (hl),$ff
        ESX     F_CLOSE
        ret

; Add the character in A to linebuf. A CR or LF ends the line.
cfg_char:
        cp      13
        jr      z,.eol
        cp      10
        jr      z,.eol
        ld      c,a
        ld      a,(line_len)
        cp      LINE_MAX
        jr      nc,.over
        ld      e,a
        ld      d,0
        ld      hl,linebuf
        add     hl,de
        ld      (hl),c
        inc     a
        ld      (line_len),a
        ret
.over:
        ld      a,LINE_MAX + 1          ; too long: ignore the line
        ld      (line_len),a
        ret
.eol:
        ld      a,(line_len)
        ld      e,a
        xor     a
        ld      (line_len),a
        ld      a,e
        cp      LINE_MAX + 1
        ret     z
        ld      d,0
        ld      hl,linebuf
        add     hl,de
        ld      (hl),0
        ; fall through to cfg_line

; Act on the line in linebuf.
cfg_line:
        ld      hl,linebuf
        call    skip_space
        ld      a,(hl)
        or      a
        ret     z
        cp      ';'
        ret     z
        cp      '#'
        ret     z
        cp      '['
        ret     z
        push    hl                      ; the key
.find:
        ld      a,(hl)
        or      a
        jr      z,.no_value
        cp      '='
        jr      z,.value
        inc     hl
        jr      .find
.no_value:
        pop     hl
        ret
.value:
        ld      (hl),0                  ; end the key
        inc     hl
        call    skip_space
        call    trim_end
        ex      de,hl                   ; DE = the value
        pop     hl                      ; HL = the key
        push    de
        call    trim_end
        pop     de

        push    de                      ; undocumented on purpose, see -d
        ld      de,key_stupid
        call    str_eq
        pop     de
        ld      bc,cfg_stupid
        jr      z,.yes_i_am
        push    de
        ld      de,key_extra
        call    str_eq
        pop     de
        ld      bc,cfg_extra
        jr      z,.yes_i_am

        push    de
        ld      de,key_default
        call    str_eq
        pop     de
        ret     nz
        ex      de,hl                   ; default_slot=N
        call    parse_dec
        ld      b,CFG_BAD
        jr      nc,.set
        ld      (cfg_default),a
        ld      b,CFG_SET
.set:
        ld      a,b
        ld      (cfg_default_state),a
        ret
.yes_i_am:
        ex      de,hl                   ; BC = flag, set if the value matches
        ld      de,val_yes
        call    str_eq
        ld      a,0
        jr      nz,.flag
        inc     a
.flag:
        ld      (bc),a
        ret

; Move HL past spaces and tabs.
skip_space:
        ld      a,(hl)
        cp      ' '
        jr      z,.next
        cp      9
        ret     nz
.next:
        inc     hl
        jr      skip_space

; Cut the spaces and tabs off the end of the null-terminated text at HL.
; HL is kept.
trim_end:
        push    hl
        ld      d,h
        ld      e,l
.find:
        ld      a,(hl)
        or      a
        jr      z,.back
        inc     hl
        jr      .find
.back:
        push    hl
        or      a
        sbc     hl,de
        pop     hl
        jr      z,.done
        dec     hl
        ld      a,(hl)
        cp      ' '
        jr      z,.cut
        cp      9
        jr      nz,.done
.cut:
        ld      (hl),0
        jr      .back
.done:
        pop     hl
        ret

; Z if the null-terminated texts at HL and DE are equal. HL and DE are kept.
str_eq:
        push    hl
        push    de
.next:
        ld      a,(de)
        cp      (hl)
        jr      nz,.done
        or      a
        jr      z,.done
        inc     hl
        inc     de
        jr      .next
.done:
        pop     de
        pop     hl
        ret

; ***************************************************************************
; * Flash access                                                            *
; ***************************************************************************

; The address guard. DE = page in the slot, C = command with a 3-byte
; address, B = the same command with a 4-byte address. Puts the command
; and the flash address of the page in cmdbuf, and returns B = bytes to
; send. Stops with an error if the address is outside
; [first_page, end_page), or if an erase does not start on a 32K block.
; Slots start on a block and hold whole blocks, so an erase that starts
; inside the slot ends inside it.
slot_cmd:
        ld      hl,(first_page)
        ld      a,(first_page + 2)
        add     hl,de
        adc     a,0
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
; * File and progress helpers                                               *
; ***************************************************************************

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
read_chunk:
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

; Move on to the next page, with a dot for each 128K.
next_page:
        ld      hl,(cur_page)
        inc     hl
        ld      (cur_page),hl
        ; fall through to progress

; A dot when cur_page is a multiple of 512 pages (128K).
progress:
        ld      a,(cur_page)
        or      a
        ret     nz
        ld      a,(cur_page + 1)
        and     1
        ret     nz
        ld      a,'.'
        rst     $10
        ret

; Every page of the file must have been handled.
check_all_pages:
        ld      hl,(cur_page)
        ld      de,(file_pages)
        or      a
        sbc     hl,de
        ret     z
        ld      hl,msg_changed
        jp      err_custom

; ***************************************************************************
; * Text helpers                                                            *
; ***************************************************************************

print_slot:
        ld      a,(slot)
        ld      l,a
        ld      h,0
        jp      print_dec

; HL = null-terminated decimal text, 1 to 3 digits. Returns Fc=1 and
; A = its value, or Fc=0 if it is not a number from 0 to 255.
parse_dec:
        ld      c,0                     ; value
        ld      b,0                     ; digits
.digit:
        ld      a,(hl)
        or      a
        jr      z,.end
        sub     '0'
        cp      10
        ret     nc
        ld      e,a
        ld      a,c
        cp      26
        ret     nc
        add     a,a                     ; value * 10
        ld      d,a
        add     a,a
        add     a,a
        add     a,d
        add     a,e
        jr      c,.bad
        ld      c,a
        inc     hl
        inc     b
        jr      .digit
.end:
        ld      a,b
        or      a
        ret     z                       ; no digits, Fc=0
        ld      a,c
        scf
        ret
.bad:
        or      a
        ret

        include "common.asm"

; ***************************************************************************
; * Boards                                                                  *
; ***************************************************************************

; Copied to board..part_name.
board_ks1:      db      31, CAP_16MB
                dw      2048, part_ks1  ; 512K slots
board_ks2:      db      14, CAP_32MB
                dw      8704, part_ks2  ; 2176K slots
board_ks3:      db      14, CAP_32MB
                dw      8704, part_ks3
BOARD_SIZE      equ     board_ks2 - board_ks1

part_ks1:       db      "6slx16", 0
part_ks2:       db      "7a15t", 0
part_ks3:       db      "7a35t", 0

core_bit:       db      "core.bit", 0
core_bit_end:

cfg_path:       db      "C:/sys/bootcore.cfg", 0
key_default:    db      "default_slot", 0
key_stupid:     db      "stupid", 0     ; undocumented on purpose, see -d
key_extra:      db      "extra_stupid", 0
val_yes:        db      "yes-i-am", 0

; ***************************************************************************
; * Variables                                                               *
; ***************************************************************************

board:
last_slot:      db      0
capacity:       db      0               ; JEDEC capacity byte the board needs
pages_per_slot: dw      0
part_name:      dw      0

slot:           db      0
have_slot:      db      0               ; 1: -s was given

; cfg_default_state values.
CFG_NONE        equ     0
CFG_SET         equ     1
CFG_BAD         equ     2
cfg_default_state: db   CFG_NONE
cfg_default:    db      0
cfg_stupid:     db      0               ; 1: stupid=yes-i-am
cfg_extra:      db      0               ; 1: extra_stupid=yes-i-am

; danger values: the switch given, undocumented on purpose (see -d).
DANGER          equ     1               ; -d
DANGER_EXTRA    equ     2               ; -dx
danger:         db      0
line_len:       db      0
incomplete:     db      0               ; 1 once the erase has started
addr4b:         db      0               ; 1: 4 address bytes
first_page:     ds      3               ; first page of the slot
end_page:       ds      3               ; first page after the slot
slot_pages:     dw      0
abs_page:       ds      3
file_pages:     dw      0
cur_page:       dw      0               ; page in the slot
page_ptr:       dw      0
chunk_left:     dw      0
count:          db      0
poll_high:      db      0
status:         db      0
part_field:     dw      0
part_len:       db      0
statbuf:        ds      11

; ***************************************************************************
; * Messages                                                                *
; ***************************************************************************

msg_usage:
        db      "BOOTCORE: write a core to a", 13
        db      "flash slot and start it", 13
        db      13
        db      ".bootcore [-s N] [PATH]", 13
        db      "  -s N  write to slot N (8 up)", 13
        db      "  PATH  a core.bit file, or a", 13
        db      "        directory with core.bit", 13
        db      "        (default: current dir)", 13
        db      "  -h    show this help", 13
        db      13
        db      "Without -s, default_slot=N in", 13
        db      "C:/sys/bootcore.cfg is used.", 13, 0

msg_id:         db      "Flash ID "
msg_id_hex:     db      "xx xx xx", 13, 0
msg_slot:       db      "Slot ", 0
msg_erase:      db      "Erase  ", 0
msg_write:      db      "Write  ", 0
msg_verify:     db      "Verify ", 0
msg_start:      db      "Starting slot ", 0
msg_incomplete: db      " is now incomplete", 13, 0
msg_bad_at:     db      " differs at offset "
msg_bad_hex:    db      "xxxxxx", 13, 0
msg_range:      db      "Slots are 8 to ", 0
msg_core_for:   db      "Core is for ", 0
msg_no_slot_hint:
        db      "Use -s N, or set default_slot=N", 13
        db      "in C:/sys/bootcore.cfg", 13, 0
msg_board_needs: db     "Board needs ", 0
msg_dangerous:  db      "This is Dangerous", 13, 0
msg_extra_dangerous: db "This is EXTRA Dangerous", 13, 0
msg_slot0:      db      " has the anti-brick core.", 13
        db      "If it is lost, only JTAG or a", 13
        db      "flash programmer can recover", 13
        db      "this Next.", 13, 0
msg_slot1:      db      " has the Next core.", 13, 0
msg_slot_sys:   db      " is a system slot.", 13, 0
msg_press_y:    db      "Press Y to write it. Any other", 13
        db      "key stops.", 0

msg_bad_slot:   db      "Slot out of rang", 'e' | $80
msg_default_range: db   "default_slot out of rang", 'e' | $80
msg_no_slot:    db      "No slot give", 'n' | $80
msg_bad_default: db     "Bad default_slot valu", 'e' | $80
msg_long_path:  db      "Path too lon", 'g' | $80
msg_bad_header: db      "Not a .bit cor", 'e' | $80
msg_wrong_part: db      "Core for another boar", 'd' | $80
msg_too_big:    db      "Core too big for slo", 't' | $80
msg_flash_size: db      "Flash size does not match boar", 'd' | $80
msg_guard:      db      "Address outside slo", 't' | $80
msg_timeout:    db      "Flash timeou", 't' | $80
msg_changed:    db      "File size change", 'd' | $80
msg_verify_fail: db     "Verify faile", 'd' | $80
msg_stopped:    db      "Stopped, nothing writte", 'n' | $80

code_end:
        ASSERT  code_end <= fname, Code overlaps the path buffer
        ASSERT  buffer + CHUNK_SIZE <= $4000, Buffer overflows the dot command area
