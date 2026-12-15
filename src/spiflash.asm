; ***************************************************************************
; * SPIFLASH: back up the FPGA configuration flash of a ZX Spectrum Next    *
; ***************************************************************************
;
; This tool only ever sends READ commands to the flash: 0x9F (JEDEC Read ID),
; 0x03 (READ, 24-bit address) and 0x13 (READ4B, 32-bit address). No
; write-enable, erase or program command appears anywhere in this code. The
; only flash command bytes sent are FLASH_READ_ID, FLASH_READ and
; FLASH_READ4B, through cmdbuf.
;
; Flash access uses an interface the core marks "internal use only"
; (ports.txt, port 0xE7 bit 7). It needs config mode (NextReg 0x03 bits 2:0 =
; 111), which the dot command enters and leaves around each SPI command, with
; interrupts off. esxDOS is only ever called with config mode off.
;
; Usage: .SPIFLASH -b FILE
;        .SPIFLASH -h

        DEVICE  NOSLOT64K

; esxDOS hook codes, called as rst $08 + code byte.
M_ERRH          equ     $95
F_OPEN          equ     $9a
F_CLOSE         equ     $9b
F_WRITE         equ     $9e

; f_open mode: write access, create a new file, fail if it exists.
MODE_CREATE_NEW equ     $02 | $04

; NextRegs and ports.
NR_MACHINE_ID   equ     $00
NR_MACHINE_TYPE equ     $03
NR_CPU_SPEED    equ     $07
NR_BOARD_ID     equ     $0f
NR_SELECT       equ     $243b
PORT_SPI_CS     equ     $e7
PORT_SPI_DATA   equ     $eb

; NextReg 0x00: the Next core reports $x A, where the high nibble names the
; hardware (nextreg.txt). $0A is a ZX Spectrum Next.
MACHINE_ID_NEXT equ     $0a
CONFIG_MODE_ON  equ     $07             ; bits 2:0 = 111, bit 7 = 0, bit 3 = 0
CS_FLASH        equ     $7f
CS_NONE         equ     $ff
SPEED_28MHZ     equ     3

; The only flash commands this tool sends.
FLASH_READ_ID   equ     $9f             ; JEDEC ID: maker, type, capacity
FLASH_READ      equ     $03             ; 3 address bytes
FLASH_READ4B    equ     $13             ; 4 address bytes

; JEDEC capacity byte n means 2^n bytes.
CAP_MIN         equ     $10             ; 64 KB
CAP_MAX_3B      equ     $18             ; 16 MB, the largest with READ
CAP_32MB        equ     $19             ; 32 MB, read with READ4B

; BASIC system variable that holds a RST $08 + error code pair.
RAMRST          equ     $5b5d

; One chunk is read from the flash, then written to the file.
CHUNK_PAGES     equ     16              ; 256-byte pages per chunk
CHUNK_SIZE      equ     CHUNK_PAGES * 256

; Fixed buffers at the top of the 8K dot command area. Not part of the file.
fname           equ     $2f00           ; 256 bytes, filename argument
buffer          equ     $3000           ; CHUNK_SIZE bytes, flash data

        macro   ESX code
        rst     $08
        db      code
        endm

        org     $2000

; ***************************************************************************
; * Entry: HL = argument tail (0 if none)                                   *
; ***************************************************************************

start:
        ld      (saved_sp),sp
        ex      de,hl                   ; DE = argument tail
        ld      bc,NR_SELECT
        ld      a,NR_CPU_SPEED
        out     (c),a
        inc     b
        in      a,(c)
        and     3                       ; bits 1:0 = programmed speed
        ld      (saved_speed),a
        ex      de,hl

        ld      a,h
        or      l
        jp      z,show_usage
        ld      de,fname
        call    get_arg
        jp      nc,show_usage
        call    check_option
        cp      'h'
        jp      z,show_usage
        cp      'b'
        jp      nz,show_usage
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

        ld      a,NR_MACHINE_TYPE
        call    read_nextreg
        and     7
        ld      hl,msg_bad_type
        jp      z,err_custom            ; 0: config mode is already on
        cp      5
        jp      nc,err_custom
        ld      (machine_type),a        ; 1-4, written back to leave config mode

        nextreg NR_CPU_SPEED,SPEED_28MHZ
        ld      hl,errh_handler
        ESX     M_ERRH

; ---------------------------------------------------------------------------
; Find the flash size: JEDEC ID first, board ID only on a Next with no answer.
; ---------------------------------------------------------------------------

        ld      hl,cmdbuf
        ld      (hl),FLASH_READ_ID
        ld      hl,idbuf
        ld      (xfer_dest),hl
        ld      b,1                     ; command, no address
        ld      d,3                     ; maker, type, capacity
        ld      e,1
        call    spi_xfer

        ld      hl,idbuf                ; 00 00 00 or FF FF FF: no answer
        ld      a,(hl)
        inc     hl
        cp      (hl)
        jr      nz,.answered
        inc     hl
        cp      (hl)
        jr      nz,.answered
        or      a
        jr      z,.no_answer
        inc     a
        jr      z,.no_answer
.answered:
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
        jr      .sized
.unknown:
        ld      de,msg_unknown_hex
        call    id_to_hex
        ld      hl,msg_unknown_hex + 7
        set     7,(hl)
        ld      hl,msg_unknown
        jp      err_custom

.no_answer:
        ld      a,(machine_id)
        cp      MACHINE_ID_NEXT
        ld      hl,msg_no_flash
        jp      nz,err_custom
        ld      a,NR_BOARD_ID           ; nextreg.txt, NextReg 0x0F
        call    read_nextreg
        and     $0f
        ld      b,CAP_MAX_3B            ; 0, 1 = Issue 2, 3: W25Q128JV, 16 MB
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
        ld      (end_page),hl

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
        call    read_chunk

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
        ld      de,(end_page)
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
        jr      exit

.short:
        ld      hl,msg_short
        ; fall through to err_custom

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

; Close the file if it is open, and restore the CPU speed.
cleanup:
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

; ***************************************************************************
; * Flash access                                                            *
; ***************************************************************************

; Read one chunk: CHUNK_SIZE bytes from flash address (page_top:page) * 256
; into buffer.
read_chunk:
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
        ; fall through to spi_xfer

; Send the B bytes at cmdbuf to the flash, then read E blocks of D bytes
; (D = 0: 256) to (xfer_dest). Config mode is on only inside this routine,
; with interrupts off.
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
        in      a,(c)                   ; clock the first byte in
.block:
        ld      b,d
        nop
        inir
        dec     e
        jr      nz,.block

        ld      a,CS_NONE
        out     (PORT_SPI_CS),a
        ld      a,(machine_type)
        nextreg NR_MACHINE_TYPE,a       ; leave config mode
        pop     af
        ret     po                      ; interrupts were off
        ei
        ret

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
        ld      e,0                     ; 1 once a digit has been printed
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
.digit:
        ld      a,'0' - 1
.count:
        inc     a
        add     hl,bc
        jr      c,.count
        sbc     hl,bc                   ; undo the last step (Fc=0 here)
        cp      '0'
        jr      nz,.print
        inc     e
        dec     e
        ret     z                       ; leading zero
.print:
        ld      e,1
        push    de
        push    hl
        rst     $10
        pop     hl
        pop     de
        ret

; Write the 3 bytes at idbuf to DE as "xx xx xx".
id_to_hex:
        ld      hl,idbuf
        ld      b,3
.byte:
        ld      a,(hl)
        rrca
        rrca
        rrca
        rrca
        call    .nibble
        ld      a,(hl)
        call    .nibble
        inc     hl
        inc     de                      ; skip the space
        djnz    .byte
        ret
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

; For the argument in fname: if it is "-x", return A = x in lower case;
; otherwise return A = 0. HL is kept.
check_option:
        ld      a,(fname)
        cp      '-'
        jr      nz,.not_option
        ld      a,(fname + 2)
        or      a
        jr      nz,.not_option          ; longer than 2 characters
        ld      a,(fname + 1)
        or      $20
        ret
.not_option:
        xor     a
        ret

; ***************************************************************************
; * Variables                                                               *
; ***************************************************************************

saved_sp:       dw      0
saved_speed:    db      0
machine_id:     db      0
machine_type:   db      0
handle:         db      $ff
capacity:       db      0               ; JEDEC capacity byte: 2^n bytes
read_cmd:       db      0
addr4b:         db      0               ; 1: 4 address bytes
end_page:       dw      0               ; flash address bits 31-16 at the end
page:           dw      0               ; flash address bits 23-8
page_top:       db      0               ; flash address bits 31-24
xfer_dest:      dw      0
idbuf:          ds      3
cmdbuf:         ds      5               ; command and address bytes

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

msg_id:         db      "Flash ID "
msg_id_hex:     db      "xx xx xx", 13, 0
msg_board:      db      "No flash ID, board ID "
msg_board_digit: db     "0 used", 13, 0
msg_written:    db      " KB written", 13, 0

msg_not_next:   db      "Not a ZX Spectrum Nex", 't' | $80
msg_bad_board:  db      "Unknown board I", 'D' | $80
msg_bad_type:   db      "Unknown machine typ", 'e' | $80
msg_no_flash:   db      "No flash foun", 'd' | $80
msg_short:      db      "Write incomplet", 'e' | $80
msg_unknown:    db      "Unknown flash "
msg_unknown_hex: db     "xx xx xx"      ; bit 7 set on the last at run time

code_end:
        ASSERT  code_end <= fname, Code overlaps the filename buffer
        ASSERT  buffer + CHUNK_SIZE <= $4000, Buffer overflows the dot command area
        ASSERT  page_top == page + 2, page_top must follow page
