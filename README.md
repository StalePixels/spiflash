# SPIFLASH and BOOTCORE

Two dot commands for the FPGA configuration flash of the ZX Spectrum Next. `.SPIFLASH` backs up the whole flash chip to a file. `.bootcore` writes a core into a flash slot and starts it.

## SPIFLASH

`.SPIFLASH` is a dot command for the ZX Spectrum Next and its clones. It copies the whole FPGA configuration flash chip into a file on the SD card, so you have a backup of every core and the boot data on the chip.

It runs on every Next board, and on the Next core on other hardware: the anti-brick core, UnAmiga, UnAmiga Reloaded, SiDi, MiST, MiSTer and ZX-DOS. It accepts any machine where NextReg 0x00 ends in hex digit A, and refuses everything else, emulators that report 0x08 included.

### How it finds the flash size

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

### Usage

```
.SPIFLASH -b FILE
.SPIFLASH -h
```

`-b FILE` writes the backup to FILE. The file must not exist yet; `.SPIFLASH` never overwrites a file. Put the name in double quotes if it has a space or a colon, for example `.SPIFLASH -b "c:/flash.bin"`. NextBASIC ends the command at an unquoted colon, so `-b c:/flash.bin` writes a file named `c`.

`-h`, or no arguments, prints the usage.

While it copies, one line shows the amount copied, the total and the speed, for example `Read 12.5MB/32MB (85KB/s)`. At the end, the command prints the size written in KB. The CPU runs at 28 MHz during the copy and goes back to its old speed afterwards, also after an error.

## BOOTCORE

`.bootcore` writes an FPGA core file into a slot of the flash chip, reads it back to check it, and then starts it. It needs no help from the NextZXOS firmware, so it works on every Next board.

It runs only on a ZX Spectrum Next (NextReg 0x00 = 0x0A). It refuses clones, other machines and emulators, because their slot layout is not known.

### Usage

```
.bootcore [-s N] [PATH]
.bootcore -h
```

`-s N` is the slot to write. Without `-s`, the command uses `default_slot` from the settings file (see below). There is no built-in default slot: with no `-s` and no `default_slot`, the command stops with "No slot given". PATH is a core file, or a directory that holds `core.bit`. Without PATH, the command uses `core.bit` in the current directory. Put a path with a drive letter in double quotes, for example `.bootcore -s 14 "c:/machines/mycore"`.

`-h`, or no arguments, prints the usage.

### Settings file

`C:/sys/bootcore.cfg` is an optional settings file in INI style, with one `key=value` per line. The command reads it each time it runs. A missing file is not an error.

| Key | Meaning |
|---|---|
| `default_slot` | The slot to write when the command line has no `-s`. It must be a slot you can write (see the table below), or the command stops with "default_slot out of range". |

Keys and values are case-sensitive, and spaces around the `=` are allowed. Blank lines, lines that start with `;` or `#`, `[section]` lines and unknown keys are ignored. For example:

```
; .bootcore settings
default_slot=14
```

### Slots

| Board ID | Board | Slot size | Slots you can write |
|---|---|---|---|
| 0, 1 | Issue 2 and 3 (KS1, Spartan-6) | 512 KB | 8 to 31 |
| 2 | Issue 4 (KS2, Artix-7 15T) | 2176 KB | 8 to 14 |
| 3 | Issue 5 (KS3, Artix-7 35T) | 2176 KB | 8 to 14 |

Slots 0 to 7 belong to the system. Slot 0 holds the anti-brick core and slot 1 holds the Next core. Other board IDs stop with "Unknown board ID".

A KS3 comes with factory cores in slots 8 and 9. The SD card only has KS1 builds of those cores, so a backup made with `.SPIFLASH` is the only other copy. Back up the flash before you write to those slots.

### Checks

Before it erases anything, `.bootcore` checks:

- The file starts with a valid Xilinx `.bit` header, the same check the firmware makes.
- The part name in the header starts with the board's part: `6slx16` for KS1, `7a15t` for KS2, `7a35t` for KS3. A core for another board stops with "Core for another board", and the command prints both part names.
- The file fits in the slot.
- The flash chip answers the JEDEC ID command (0x9F) and its size matches the board: 16 MB for KS1, 32 MB for KS2 and KS3. If no chip answers, the command stops with "No flash found". There is no board ID fallback here, because `.bootcore` never writes to a chip that did not identify itself.

### Writing

The command erases only the 32 KB blocks the file needs, writes the file from the start of the slot, header included, and then reads the slot back and compares it with the file. The erase, the write and the check each show one line with the amount done, the total and the speed, for example `Write 1.5MB/2MB (190KB/s)`. Every flash address goes through one check that refuses anything outside the slot.

When the slot matches the file, the command starts the core, the same way the firmware does.

If anything goes wrong after the erase has started, the command prints "Slot N is now incomplete" and does not start the core. A failed check also prints the first offset that differs. Write the slot again before you use it.

## Building

You need `sjasmplus` 1.24 or later on the PATH.

```
make
```

The dot commands are `build/SPIFLASH` and `build/BOOTCORE`. Copy them to `C:/DOT/SPIFLASH` and `C:/DOT/BOOTCORE` on the SD card.

## Risk

The flash interface these tools use is not a public one. The core documents port 0xE7 bit 7, the flash select, as "internal use only", and it only works in config mode (NextReg 0x03 bits 2:0 = 111). Both enter config mode with interrupts off for each flash command, and leave it again before they use the SD card.

A backup with `.SPIFLASH` only reads the flash. The only commands it sends to the chip are 0x9F (read ID), 0x03 (read) and 0x13 (read with a 32-bit address).

`.bootcore` erases and programs the flash, with the same commands as the firmware: 0x06 (write enable), 0x52 or 0x5C (erase 32 KB), 0x02 or 0x12 (program 256 bytes), 0x05 (read status) and 0x04 (write disable). The second command of each pair takes a 32-bit address and is used on 32 MB chips.

A future core could close this path. On such a core no chip answers. On a ZX Spectrum Next the `.SPIFLASH` board ID fallback then writes a file that does not hold the flash contents, and on other machines it stops with "No flash found". `.bootcore` stops with "No flash found" and writes nothing.
