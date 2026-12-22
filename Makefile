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

# The SPUN release zips: the dot command as NAME.DOT and its readme, at the root.
zips: $(BUILD)/spiflash.zip $(BUILD)/bootcore.zip

$(BUILD)/spiflash.zip: $(BUILD)/SPIFLASH spiflash.txt
$(BUILD)/bootcore.zip: $(BUILD)/BOOTCORE bootcore.txt
$(BUILD)/%.zip:
	rm -rf $@ $(BUILD)/zip/$*
	mkdir -p $(BUILD)/zip/$*
	cp $< $(BUILD)/zip/$*/$(notdir $<).DOT
	cp $*.txt $(BUILD)/zip/$*/
	cd $(BUILD)/zip/$* && zip -X ../../$*.zip *

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)

.PHONY: all zips clean
