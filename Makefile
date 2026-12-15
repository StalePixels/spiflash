# Build the SPIFLASH dot command with sjasmplus.

ASM      ?= sjasmplus
ASMFLAGS := --zxnext --nologo --msg=war --fullpath

BUILD    := build
TARGET   := $(BUILD)/SPIFLASH

all: $(TARGET)

$(TARGET): src/spiflash.asm | $(BUILD)
	$(ASM) $(ASMFLAGS) --raw=$@ --lst=$(BUILD)/spiflash.lst --sld=$(BUILD)/spiflash.sld $<

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)

.PHONY: all clean
