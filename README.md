# SPIFLASH

`.SPIFLASH` is a dot command for the ZX Spectrum Next. It copies the whole FPGA configuration flash chip into a file on the SD card, so you have a backup of every core and the boot data on the chip.

It runs on every Next board:

| Board | Flash chip | Backup size |
|---|---|---|
| Issue 2 and 3 (KS1, Spartan-6) | W25Q128JV | 16 MB |
| Issue 4 and 5 (KS2, Artix-7) | MX25L25645G | 32 MB |

The command reads NextReg 0x0F to find the board and picks the chip size and read command from that. It refuses to run on anything that does not report itself as a ZX Spectrum Next, or on a board ID it does not know.

## Usage

```
.SPIFLASH -b FILE
.SPIFLASH -h
```

`-b FILE` writes the backup to FILE. The file must not exist yet; `.SPIFLASH` never overwrites a file. Put the name in double quotes if it has a space or a colon, for example `.SPIFLASH -b "c:/flash.bin"`. NextBASIC ends the command at an unquoted colon, so `-b c:/flash.bin` writes a file named `c`.

`-h`, or no arguments, prints the usage.

A dot appears for each 512 KB copied. At the end, the command prints the number of bytes written. The CPU runs at 28 MHz during the copy and goes back to its old speed afterwards, also after an error.

## Building

You need `sjasmplus` 1.24 or later on the PATH.

```
make
```

The dot command is `build/SPIFLASH`. Copy it to `C:/DOT/SPIFLASH` on the SD card.

## Risk

The flash interface this tool uses is not a public one. The core documents port 0xE7 bit 7, the flash select, as "internal use only", and it only works in config mode (NextReg 0x03 bits 2:0 = 111). `.SPIFLASH` enters config mode with interrupts off, reads one 4 KB chunk, and leaves config mode again before it writes that chunk to the file.

The tool only reads the flash. The only commands it sends to the chip are the read commands 0x03 (Issue 2 and 3) and 0x13 (Issue 4 and 5). It has no code to enable writes, erase or program the chip.

A future core could close this path. On such a core, `.SPIFLASH` still writes a file, but the file does not hold the flash contents.
