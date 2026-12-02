.PHONY: mac-tools
.DEFAULT_GOAL := mac-tools
BUILD ?= build
MAC_CC = xcrun --sdk macosx clang
BASE_CFLAGS = -std=c11 -O2 -Wall -Wextra -mmacosx-version-min=13.0
OBJC_FLAGS = $(BASE_CFLAGS) -fblocks -fobjc-arc

ifeq ($(shell uname -s),Darwin)
$(BUILD):
	mkdir -p "$@"

$(BUILD)/agx_macos_device.o: src/agx_macos_device.c src/agx_macos_device.h | $(BUILD)
	$(MAC_CC) $(BASE_CFLAGS) -c $< -o "$@"

$(BUILD)/agx-iokit-list: src/agx_iokit_list.c $(BUILD)/agx_macos_device.o | $(BUILD)
	$(MAC_CC) $(BASE_CFLAGS) $^ -framework IOKit -framework CoreFoundation -o "$@"

$(BUILD)/darwin-probe: src/darwin_probe.m $(BUILD)/agx_macos_device.o | $(BUILD)
	$(MAC_CC) $(OBJC_FLAGS) $^ -framework Foundation -framework Metal -framework IOKit -framework CoreFoundation -o "$@"

$(BUILD)/surface-probe: src/surface_probe.m | $(BUILD)
	$(MAC_CC) $(OBJC_FLAGS) $< -framework Foundation -framework Metal -framework IOSurface -framework CoreFoundation -o "$@"

mac-tools: $(BUILD)/agx-iokit-list $(BUILD)/darwin-probe $(BUILD)/surface-probe
else
mac-tools:
	@echo 'mac-tools requires a macOS SDK.' >&2
	@exit 2
endif
