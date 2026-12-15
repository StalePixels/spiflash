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
; and includes defs.asm before any code.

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

msg_not_next:   db      "Not a ZX Spectrum Nex", 't' | $80
msg_bad_board:  db      "Unknown board I", 'D' | $80
msg_bad_type:   db      "Unknown machine typ", 'e' | $80
msg_no_flash:   db      "No flash foun", 'd' | $80
