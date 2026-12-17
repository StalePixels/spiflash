; ***************************************************************************
; * BOOTCORE: write an FPGA core to a flash slot of a ZX Spectrum Next,     *
; * then start it                                                           *
; ***************************************************************************
;
; The flash write sequence is the one the NextZXOS firmware uses (flashw.c,
; see write_flash in common.asm). The commands with a 4-byte address are
; used when the chip is larger than 16 MB.
;
; Every erase, program and read address comes from guard_cmd, which refuses
; any address outside the chosen slot.
;
; The core starts with NextReg 0x10 = 0x80 | slot in config mode, as the
; firmware does (cores.c), and only after the whole write reads back equal
; to the file. -n skips the read-back, and is refused with -d or -dx.
;
; A core whose folder holds a core.cfg is started by the firmware instead,
; the way .CORE starts a core, so the firmware loads what core.cfg asks for
; first (see check_handover).
;
; Settings come from C:/sys/bootcore.cfg, an INI file of key=value lines.
; default_slot=N is the slot to use when the command line has no -s.
;
; Usage: .bootcore [-s N] [-n] [PATH [FILE]]
;        .bootcore -h

        DEVICE  NOSLOT64K

        include "defs.asm"

RESERVED_SLOTS  equ     8               ; slots 0-7 belong to the system

; Xilinx .bit header limits (cores.c, parseBitstream).
MAX_BIT_NAME    equ     80
MAX_DATE        equ     11
MAX_TIME        equ     9
MAX_PART        equ     64              ; keeps the whole header in 256 bytes

; One chunk is read from the file, then written to the flash page by page.
CHUNK_SIZE      equ     2048

; Lines in the settings file longer than this are ignored.
LINE_MAX        equ     254

; The verify failure reports the offset in the slot as 3 bytes.
BAD_HEX_BYTES   equ     3

; The firmware's COREBOOT record (misc.h in the firmware source): "COREBOOT",
; the core folder and the file for the core, 16 bytes each, padding, and a
; checksum byte that makes all 128 bytes add up to COREBOOT_SUM. .CORE
; writes names of up to 15 characters, so each one ends with a 0.
COREBOOT_SIZE   equ     128
COREBOOT_NAME   equ     16
COREBOOT_SUM    equ     $cb

; F_READDIR returns the long name, then the short name (NextZXOS 2.07 on).
DIR_LFN_SHORT   equ     $18
ATTR_DIR        equ     $10
MIN_NEXTZXOS    equ     $0207

; Fixed buffers at the top of the 8K dot command area. Not part of the file.
fname           equ     $3600           ; 256 bytes, path of the core file
argbuf          equ     $3700           ; 256 bytes, one argument
pagebuf         equ     argbuf          ; 256 bytes, flash page read back
linebuf         equ     argbuf          ; 256 bytes, settings file line
buffer          equ     $3800           ; CHUNK_SIZE bytes, file data
dirent          equ     buffer + 256    ; one F_READDIR entry, after the
                                        ; F_GETCWD path at buffer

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
        ld      a,(fname)               ; the first one is PATH
        or      a
        jr      nz,.file
        push    hl
        ld      hl,argbuf
        ld      de,fname
        ld      bc,256
        ldir
        pop     hl
        jr      .next_arg

; The second one is FILE. It goes into the COREBOOT record as .CORE puts it
; there: upper case, at most 15 characters.
.file:
        ld      a,(cb_file)             ; only one FILE
        or      a
        jp      nz,show_usage
        push    hl
        ld      hl,argbuf
        ld      de,cb_file
        ld      b,COREBOOT_NAME
.file_char:
        ld      a,(hl)
        call    upcase
        ld      (de),a
        or      a
        jr      z,.file_done
        inc     hl
        inc     de
        djnz    .file_char
        ld      hl,msg_file_long
        jp      err_custom
.file_done:
        pop     hl
        jr      .next_arg

.option:
        call    check_option
        cp      'h'
        jp      z,show_usage
        cp      'd'
        jr      z,.danger
        cp      'n'
        jr      nz,.not_n
        ld      a,1
        ld      (skip_verify),a
        jp      .next_arg
.not_n:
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
        jp      .next_arg

; -d and -dx are undocumented on purpose: not in the usage text, the README
; or anywhere else. Without the settings they need, each one takes the
; same path as an unknown switch.
;   -d   slots 2-7, needs stupid=yes-i-am
;   -dx  slots 0 and 1, needs stupid=yes-i-am and extra_stupid=yes-i-am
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
        ld      a,(danger)              ; one bit for each switch given
        or      b
        ld      (danger),a
        jp      .next_arg

.unknown:
        jp      show_usage

.args_done:
        ld      a,(skip_verify)         ; -n only without -d and -dx
        or      a
        jr      z,.verify_ok
        ld      a,(danger)
        or      a
        jp      nz,show_usage
.verify_ok:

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
        call    check_handover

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

; ---------------------------------------------------------------------------
; Erase the 32K blocks the file needs, program the file, header included,
; from the start of the slot, and read the slot back. From the erase on, an
; error leaves the slot incomplete.
; ---------------------------------------------------------------------------

        call    write_flash

; ---------------------------------------------------------------------------
; The slot holds the file. Start it: through the firmware if the folder has
; a core.cfg, or else directly.
; ---------------------------------------------------------------------------

        call    write_done

        ld      hl,msg_start
        call    print_msg
        call    print_slot

        ld      a,(handover)
        or      a
        jp      nz,firmware_start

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
; the CPU speed.
cleanup         equ     cleanup_write

; ***************************************************************************
; * Checks                                                                  *
; ***************************************************************************

; A = slot. Slots 8 up to the board's last slot are allowed. Slots 0-7
; need -d or -dx (undocumented on purpose), and a slot given with -s:
; default_slot is always held to 8 and up.
;   -d   slots 2-7
;   -dx  slots 0 and 1
; A switch given for any other slot is an unknown switch: it takes the same
; path as a switch that does not exist. So does giving both.
check_slot:
        ld      b,a
        ld      a,(last_slot)
        cp      b
        jr      c,slot_range_error
        ld      a,(danger)
        or      a
        jr      nz,.switch
        ld      a,b                     ; no switch: 8 and up only
        cp      RESERVED_SLOTS
        ret     nc
        jr      slot_range_error
.switch:
        ld      c,a
        ld      a,(have_slot)           ; default_slot never takes a switch
        or      a
        jp      z,show_usage
        ld      a,b
        cp      RESERVED_SLOTS          ; 8 and up never take a switch
        jp      nc,show_usage
        cp      2
        ld      a,c
        jr      c,.system
        cp      DANGER                  ; 2-7: -d only
        ret     z
        jp      show_usage
.system:
        cp      DANGER_EXTRA            ; 0, 1: -dx only
        ret     z
        jp      show_usage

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

; Make fname the path of the core file. The board's core file name
; (core_file: core.bit, core2.bit or core3.bit) is the default:
;   empty               that name in the current directory
;   ends in / or :      that name in that directory
;   names a directory   that name in that directory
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
        cp      256 - 11                ; room for "/core2.bit" and the 0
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
        ld      hl,(core_file)
.copy_name:
        ld      a,(hl)
        ld      (de),a
        inc     hl
        inc     de
        or      a
        jr      nz,.copy_name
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
        call    get_file_pages
        or      a
        jr      nz,.too_big
        ex      de,hl
        ld      hl,(slot_pages)
        or      a
        sbc     hl,de
        ret     nc
.too_big:
        ld      hl,msg_too_big
        jp      err_custom

; ***************************************************************************
; * core.cfg: start the core through the firmware                           *
; ***************************************************************************

; A core.cfg in the core's folder asks for start-up loading: resource=,
; userfile= and config= lines put files and settings into SRAM before the
; core starts (bootCore in the firmware's cores.c). The firmware does that
; in its cores module, with nothing of NextZXOS left in memory. A dot
; command cannot: the pages those lines name start at SRAM page 0, under
; the ROM and DivMMC area that the MMU cannot reach, and pages 8-15 hold
; esxDOS and this command. So .bootcore does what .CORE does: it leaves a
; COREBOOT record in AltROM0 and makes a hard reset. The firmware then
; finds the folder, processes core.cfg, with its own file picker for a
; userfile= line when no FILE is given, and starts the folder's slot.
;
; The firmware only knows folders C:/machines/DIR that hold the board's
; core file: core.bit on KS1, core2.bit on KS2, core3.bit on KS3 (board
; table in TBBLUE.FW). It finds the slot of a folder by the design name in
; the .bit header, and skips DIR = NEXT. DIR goes in the record as its
; short name, in upper case, as .CORE sends it.
;
; Every check is made here, before anything is erased. Sets handover when
; the core starts through the firmware. No core.cfg: the core starts
; directly, and FILE is refused.
check_handover:
        ld      hl,fname                ; argbuf = fname with its last part
        ld      de,argbuf               ; replaced by core.cfg
        ld      b,d
        ld      c,e                     ; BC = after the last / or :
.copy:
        ld      a,(hl)
        ld      (de),a
        inc     hl
        inc     de
        or      a
        jr      z,.copied
        cp      '/'
        jr      z,.sep
        cp      ':'
        jr      nz,.copy
.sep:
        ld      b,d
        ld      c,e
        jr      .copy
.copied:
        push    bc
        ld      d,b
        ld      e,c
        ld      hl,core_cfg
        ld      bc,core_cfg_end - core_cfg
        ldir
        ld      a,'*'
        ld      hl,argbuf
        ld      b,MODE_READ
        ESX     F_OPEN
        pop     de
        jr      nc,.has_cfg
        ld      a,(cb_file)
        or      a
        ret     z                       ; no core.cfg: start directly
        ld      hl,msg_file_no_cfg
        jp      err_custom
.has_cfg:
        push    de
        ESX     F_CLOSE
        pop     de
        dec     d                       ; argbuf - $100 = fname: the file
        ld      hl,(core_file)          ; name, which must be the board's
        call    str_ieq
        jp      nz,.layout

        ESX     M_DOSVERSION            ; DIR_LFN_SHORT needs 2.07
        jr      c,.old_os
        ld      hl,'N' << 8 | 'X'
        or      a
        sbc     hl,bc
        jr      nz,.old_os
        ex      de,hl
        ld      de,MIN_NEXTZXOS
        sbc     hl,de                   ; Fc=0 from the equal compare
        jr      nc,.os_ok
.old_os:
        ld      hl,msg_old_os
        jp      err_custom
.os_ok:

; The folder of the file, as NextZXOS names it, must be C:/machines/DIR.
        ld      a,$ff
        ld      de,fname
        ld      hl,buffer
        ESX     F_GETCWD
        jp      c,err_esx
        ld      hl,buffer
        inc     hl
        ld      a,(hl)
        dec     hl
        cp      ':'
        jr      nz,.no_drive
        ld      a,(hl)
        call    upcase
        cp      'C'
        jp      nz,.layout
        inc     hl
        inc     hl
.no_drive:
        ld      de,machines_part
.prefix:
        ld      a,(de)
        or      a
        jr      z,.dir
        ld      c,a
        ld      a,(hl)
        call    upcase
        cp      c
        jp      nz,.layout
        inc     hl
        inc     de
        jr      .prefix
.dir:
        ld      d,h                     ; DE = DIR
        ld      e,l
.dir_end:
        ld      a,(hl)
        or      a
        jr      z,.dir_done
        inc     hl
        cp      '/'
        jr      nz,.dir_end
        dec     hl
        ld      (hl),0
        inc     hl
        ld      a,(hl)
        or      a
        jp      nz,.layout              ; a folder below DIR
.dir_done:
        ld      a,(de)
        or      a
        jp      z,.layout

; Find the short name of DIR: DIR may be its long or its short name.
        push    de
        ld      a,'*'
        ld      hl,machines_dir
        ld      b,DIR_LFN_SHORT
        ESX     F_OPENDIR
        pop     de
        jp      c,err_esx
        ld      (dir_handle),a
.entry:
        push    de
        ld      a,(dir_handle)
        ld      hl,dirent
        ESX     F_READDIR
        pop     de
        jp      c,err_esx
        or      a
        jr      z,.not_found
        ld      a,(dirent)
        and     ATTR_DIR
        jr      z,.entry
        ld      hl,dirent + 1           ; the long name
        call    str_ieq
        push    af
        call    skip_str                ; HL = the short name
        pop     af
        jr      z,.found
        call    str_ieq
        jr      nz,.entry
.found:
        ld      de,cb_dir
        ld      b,COREBOOT_NAME - 1
.short:
        ld      a,(hl)
        call    upcase
        ld      (de),a
        or      a
        jr      z,.close
        inc     hl
        inc     de
        djnz    .short
        xor     a
        ld      (de),a
.close:
        ld      a,(dir_handle)
        ESX     F_CLOSE
        ld      hl,cb_dir
        ld      de,dir_next
        call    str_eq
        jp      z,.layout
        ld      a,1
        ld      (handover),a
        ret

.not_found:
        ld      a,(dir_handle)
        ESX     F_CLOSE
.layout:
        ld      hl,msg_layout_hint
        call    print_msg
        ld      hl,(core_file)
        call    print_msg
        ld      a,13
        rst     $10
        ld      hl,msg_layout
        jp      err_custom

; Hand the start over to the firmware, as .CORE does. The COREBOOT record
; must go into AltROM0, which takes writes at 0x0000-0x3FFF only when the
; DivMMC is not paged in there, so the launcher runs from BASIC workspace
; after the dot command has ended (RST $20).
firmware_start:
        ld      hl,cb_record            ; checksum: all 128 bytes add up
        ld      b,COREBOOT_SIZE - 1     ; to COREBOOT_SUM
        xor     a
.sum:
        add     a,(hl)
        inc     hl
        djnz    .sum
        neg
        add     a,COREBOOT_SUM
        ld      (hl),a
        ld      bc,launcher_end - launcher
        push    bc
        rst     $18                     ; BC_SPACES: DE = room in workspace
        dw      BC_SPACES
        pop     bc
        ld      hl,launcher
        push    de
        ldir
        pop     hl
        rst     $20                     ; end the dot command, run HL

; Runs from BASIC workspace, entered with HL = its own address. The same
; code as the launcher in .CORE.
launcher:
        di
        nextreg NR_ALTROM,$d0           ; AltROM0 on for writes
        add     hl,cb_record - launcher
        ld      de,0
        ld      bc,COREBOOT_SIZE
        ldir                            ; the record into AltROM0
        ld      bc,NR_SELECT
        ld      a,NR_RESET
        out     (c),a
        inc     b
        in      a,(c)
        and     $80                     ; keep the expansion bus reset bit
        or      $02                     ; hard reset
        out     (c),a
.wait:
        jr      .wait
cb_record:
        db      "COREBOOT"
cb_dir:         ds      COREBOOT_NAME   ; core folder, short name
cb_file:        ds      COREBOOT_NAME   ; FILE, or empty
        ds      COREBOOT_SIZE - 8 - 2 * COREBOOT_NAME - 1
cb_sum:         db      0
launcher_end:
        ASSERT  cb_sum - cb_record == COREBOOT_SIZE - 1, COREBOOT record size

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
        jp      ask_yes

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

; Z if the null-terminated texts at HL and DE are equal, ignoring the case
; of letters. HL and DE are kept.
str_ieq:
        push    hl
        push    de
.next:
        ld      a,(de)
        call    upcase
        ld      c,a
        ld      a,(hl)
        call    upcase
        cp      c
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

; A = the character in A, with a-z made upper case.
upcase:
        cp      'a'
        ret     c
        cp      'z' + 1
        ret     nc
        and     $df
        ret

; Move HL past the next 0.
skip_str:
        ld      a,(hl)
        inc     hl
        or      a
        jr      nz,skip_str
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
; * Text helpers                                                            *
; ***************************************************************************

; Print "Slot N", for the messages of write_flash.
print_target:
        ld      hl,msg_slot
        call    print_msg
        ; fall through to print_slot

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

; Copied to board..core_file.
board_ks1:      db      31, CAP_16MB
                dw      2048, part_ks1  ; 512K slots
                dw      core_bit
board_ks2:      db      14, CAP_32MB
                dw      8704, part_ks2  ; 2176K slots
                dw      core2_bit
board_ks3:      db      14, CAP_32MB
                dw      8704, part_ks3
                dw      core3_bit
BOARD_SIZE      equ     board_ks2 - board_ks1

part_ks1:       db      "6slx16", 0
part_ks2:       db      "7a15t", 0
part_ks3:       db      "7a35t", 0

core_bit:       db      "core.bit", 0
core2_bit:      db      "core2.bit", 0
core3_bit:      db      "core3.bit", 0
core_cfg:       db      "core.cfg", 0
core_cfg_end:
machines_part:  db      "/MACHINES/", 0
machines_dir:   db      "C:/machines", 0
dir_next:       db      "NEXT", 0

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
core_file:      dw      0               ; the file the firmware uses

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
slot_pages:     dw      0
part_field:     dw      0
part_len:       db      0
handover:       db      0               ; 1: start through the firmware
dir_handle:     db      0

; ***************************************************************************
; * Messages                                                                *
; ***************************************************************************

msg_usage:
        db      "BOOTCORE - flash & boot a core", 13
        db      13
        db      ".bootcore [opts] [PATH [FILE]]", 13
        db      13
        db      "-s N  slot N (8+)", 13
        db      "-n    no verify", 13
        db      "-h    help", 13
        db      "PATH  .bit or dir (def: cwd)", 13
        db      "FILE  as .CORE NAME FILE", 13
        db      13
        db      "Config: C:/sys/bootcore.cfg", 13
        db      "  default_slot=N", 13, 0

msg_slot:       db      "Slot ", 0
msg_start:      db      "Starting slot ", 0
msg_bad_at:     db      " differs at offset "
msg_bad_hex:    db      "xxxxxx", 13, 0
msg_range:      db      "Slots are 8 to ", 0
msg_core_for:   db      "Core is for ", 0
msg_no_slot_hint:
        db      "Use -s N, or set default_slot=N", 13
        db      "in C:/sys/bootcore.cfg", 13, 0
msg_board_needs: db     "Board needs ", 0
msg_layout_hint: db     "With core.cfg the core must be", 13
        db      "C:/machines/DIR/", 0
msg_dangerous:  db      "This is Dangerous", 13, 0
msg_extra_dangerous: db "This is EXTRA Dangerous", 13, 0
msg_slot0:      db      " has the anti-brick core.", 13
        db      "If it is lost, only JTAG or a", 13
        db      "flash programmer can recover", 13
        db      "this Next.", 13, 0
msg_slot1:      db      " has the Next core.", 13, 0
msg_slot_sys:   db      " is a system slot.", 13, 0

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
msg_file_long:  db      "FILE name too lon", 'g' | $80
msg_file_no_cfg: db     "FILE needs a core.cf", 'g' | $80
msg_old_os:     db      "Needs NextZXOS v2.07", '+' | $80
msg_layout:     db      "Not a firmware core folde", 'r' | $80

code_end:
        ASSERT  code_end <= fname, Code overlaps the path buffer
        ASSERT  buffer + CHUNK_SIZE <= $4000, Buffer overflows the dot command area
        ASSERT  argbuf == fname + $100, check_handover finds fname from argbuf
