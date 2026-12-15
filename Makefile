# Build the SPIFLASH and BOOTCORE dot commands with sjasmplus.

ASM      ?= sjasmplus
ASMFLAGS := --zxnext --nologo --msg=war --fullpath

BUILD    := build
TARGETS  := $(BUILD)/SPIFLASH $(BUILD)/BOOTCORE

all: $(TARGETS)

$(BUILD)/SPIFLASH: src/spiflash.asm src/common.asm src/defs.asm | $(BUILD)
	$(ASM) $(ASMFLAGS) --raw=$@ --lst=$(BUILD)/spiflash.lst --sld=$(BUILD)/spiflash.sld $<

$(BUILD)/BOOTCORE: src/bootcore.asm src/common.asm src/defs.asm | $(BUILD)
	$(ASM) $(ASMFLAGS) --raw=$@ --lst=$(BUILD)/bootcore.lst --sld=$(BUILD)/bootcore.sld $<

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)

.PHONY: all clean
