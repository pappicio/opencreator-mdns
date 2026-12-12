# OpenCreator mDNS - build of the SoC supervisor for the Creator 5 (Ingenic X2600E, MIPS32r2 LE)
#
#   make                                  # uses the Ingenic toolchain in PATH
#   make CROSS_COMPILE=/path/to/mips-xburst2-linux-gnu-
#   make STATIC=0                         # dynamic link instead of static
#   make CROSS_COMPILE=... release-zip    # build + ../opencreator-mdns-<version>.zip
#
# Output: bin/opencreator-mdns  (copy the whole plugin folder to the printer,
# then chmod +x bin/opencreator-mdns bin/mdns-service.sh)

CROSS_COMPILE ?= mips-xburst2-linux-gnu-
CC      := $(CROSS_COMPILE)gcc
STRIP   := $(CROSS_COMPILE)strip
STATIC  ?= 1

CFLAGS  ?= -Os -Wall -Wextra -mips32r2 -mhard-float -mnan=2008 -ffunction-sections -fdata-sections
LDFLAGS ?= -Wl,--gc-sections
ifeq ($(STATIC),1)
LDFLAGS += -static
endif

TARGET  := bin/opencreator-mdns
SRC     := src/mdns_service.c

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<
	$(STRIP) $@
	@ls -l $@

NAME    := $(notdir $(CURDIR))
VERSION := $(shell sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' opencreator-plugin.json)
ZIP     := ../$(NAME)-$(VERSION).zip

release-zip: $(TARGET)
	chmod 755 $(TARGET) bin/mdns-service.sh install.sh uninstall.sh update.sh
	rm -f $(ZIP)
	cd .. && zip -qr $(abspath $(ZIP)) $(NAME) -x '$(NAME)/.git/*' '$(NAME)/.git'
	@echo "Created $(abspath $(ZIP))"

clean:
	rm -f $(TARGET)

.PHONY: all clean release-zip
