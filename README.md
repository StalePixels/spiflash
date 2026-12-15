# SPIFLASH

`.SPIFLASH` is a dot command for the ZX Spectrum Next and its clones. It copies the whole FPGA configuration flash chip into a file on the SD card, so you have a backup of every core and the boot data on the chip.

It runs on every Next board, and on the Next core on other hardware: the anti-brick core, UnAmiga, UnAmiga Reloaded, SiDi, MiST, MiSTer and ZX-DOS. It accepts any machine where NextReg 0x00 ends in hex digit A, and refuses everything else, emulators that report 0x08 included.

## How it finds the flash size

First it asks the chip for its JEDEC ID (command 0x9F) and prints the three ID bytes: maker, type and capacity. A capacity byte n means a chip of 2^n bytes.

- Capacity 0x10 to 0x18 (64 KB to 16 MB): read with command 0x03 and a 24-bit address.
- Capacity 0x19 (32 MB): read with command 0x13 and a 32-bit address.
- Any other capacity: the command stops with "Unknown flash" and the three ID bytes, so you can report them.

An ID of 00 00 00 or FF FF FF means no chip answered. On a ZX Spectrum Next (NextReg 0x00 = 0x0A) the command then falls back to the board ID in NextReg 0x0F and says so:

| Board ID | Board | Flash chip | Backup size |
|---|---|---|---|
| 0, 1 | Issue 2 and 3 (KS1, Spartan-6) | W25Q128JV | 16 MB |
| 2, 3 | Issue 4 and 5 (KS2, Artix-7) | MX25L25645G | 32 MB |

Other board IDs stop with "Unknown board ID". On any other machine, no answer stops with "No flash found". When a chip answers, its ID decides the size, even if the board ID says something else.

## Usage

```
.SPIFLASH -b FILE
.SPIFLASH -h
```

`-b FILE` writes the backup to FILE. The file must not exist yet; `.SPIFLASH` never overwrites a file. Put the name in double quotes if it has a space or a colon, for example `.SPIFLASH -b "c:/flash.bin"`. NextBASIC ends the command at an unquoted colon, so `-b c:/flash.bin` writes a file named `c`.

`-h`, or no arguments, prints the usage.

A dot appears for each 512 KB copied. At the end, the command prints the size written in KB. The CPU runs at 28 MHz during the copy and goes back to its old speed afterwards, also after an error.

## Building

You need `sjasmplus` 1.24 or later on the PATH.

```
make
```

The dot command is `build/SPIFLASH`. Copy it to `C:/DOT/SPIFLASH` on the SD card.

## Risk

The flash interface this tool uses is not a public one. The core documents port 0xE7 bit 7, the flash select, as "internal use only", and it only works in config mode (NextReg 0x03 bits 2:0 = 111). `.SPIFLASH` enters config mode with interrupts off, sends one command (the ID read, or the read of one 4 KB chunk), and leaves config mode again before it writes anything to the file.

The tool only reads the flash. The only commands it sends to the chip are 0x9F (read ID), 0x03 (read) and 0x13 (read with a 32-bit address). It has no code to enable writes, erase or program the chip.

A future core could close this path. On such a core no chip answers. On a ZX Spectrum Next the board ID fallback then writes a file that does not hold the flash contents, and on other machines the command stops with "No flash found".
