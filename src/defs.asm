; ***************************************************************************
; * Definitions shared by SPIFLASH and BOOTCORE                             *
; ***************************************************************************

; esxDOS hook codes, called as rst $08 + code byte.
M_DOSVERSION    equ     $88
M_ERRH          equ     $95
F_OPEN          equ     $9a
F_CLOSE         equ     $9b
F_READ          equ     $9d
F_WRITE         equ     $9e
F_SEEK          equ     $9f
F_FSTAT         equ     $a1
F_OPENDIR       equ     $a3
F_READDIR       equ     $a4
F_GETCWD        equ     $a8

; NextRegs and ports.
NR_MACHINE_ID   equ     $00
NR_RESET        equ     $02
NR_MACHINE_TYPE equ     $03
NR_CPU_SPEED    equ     $07
NR_BOARD_ID     equ     $0f
NR_CORE_BOOT    equ     $10
NR_ALTROM       equ     $8c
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

; Flash commands. The second command of each pair takes a 4-byte address.
FLASH_READ_ID   equ     $9f             ; JEDEC ID: maker, type, capacity
FLASH_READ      equ     $03
FLASH_READ4B    equ     $13
FLASH_WREN      equ     $06
FLASH_WRDI      equ     $04
FLASH_STATUS    equ     $05
FLASH_ERASE32   equ     $52
FLASH_ERASE32_4B equ    $5c
FLASH_PROG      equ     $02
FLASH_PROG4B    equ     $12

; JEDEC capacity byte n means 2^n bytes.
CAP_16MB        equ     $18             ; the largest with 3-byte addresses
CAP_32MB        equ     $19

PAGES_PER_BLOCK equ     128             ; 256-byte pages in a 32K erase block

; Status polls before a busy flash counts as failed, in units of 65536.
; One poll takes about 10 microseconds at 28 MHz, so this is about 20 s,
; well above the longest erase time in either chip's data sheet.
POLL_LIMIT      equ     32

; f_open mode: read access, open an existing file.
MODE_READ       equ     $01

; BASIC system variables.
RAMRST          equ     $5b5d           ; holds a RST $08 + error code pair
SCR_CT          equ     $5c8c           ; lines left before the scroll? prompt
FRAMES          equ     $5c78           ; 3 bytes, counts up at 50 Hz

; 48K ROM routine, called with RST $18: makes BC bytes of room in the BASIC
; workspace and returns DE = its first byte.
BC_SPACES       equ     $0030

        macro   ESX code
        rst     $08
        db      code
        endm
