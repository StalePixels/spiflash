; ***************************************************************************
; * Definitions shared by SPIFLASH and BOOTCORE                             *
; ***************************************************************************

; esxDOS hook codes, called as rst $08 + code byte.
M_ERRH          equ     $95
F_OPEN          equ     $9a
F_CLOSE         equ     $9b
F_READ          equ     $9d
F_WRITE         equ     $9e
F_SEEK          equ     $9f
F_FSTAT         equ     $a1
F_OPENDIR       equ     $a3

; NextRegs and ports.
NR_MACHINE_ID   equ     $00
NR_MACHINE_TYPE equ     $03
NR_CPU_SPEED    equ     $07
NR_BOARD_ID     equ     $0f
NR_CORE_BOOT    equ     $10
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

FLASH_READ_ID   equ     $9f             ; JEDEC ID: maker, type, capacity

; BASIC system variable that holds a RST $08 + error code pair.
RAMRST          equ     $5b5d

        macro   ESX code
        rst     $08
        db      code
        endm
