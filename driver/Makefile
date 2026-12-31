# Builds AudioRouter.driver and tests it without installing it.
#
#   make            builds ../build/AudioRouter.driver, signed ad hoc
#   make test       loads the driver in a test program, plain and with sanitizers
#   make clean      removes the driver's build files
#
# Nothing here installs the driver or needs sudo. scripts/install-driver.sh does that.

NAME        := AudioRouter
BUILD       := ../build
BUNDLE      := $(BUILD)/$(NAME).driver
SAN_BUNDLE  := $(BUILD)/sanitized/$(NAME).driver
MIN_MACOS   := 15.0
CC          := xcrun clang
WARNINGS    := -Wall -Wextra -Wshadow -Wconversion -Wno-sign-conversion -Wno-four-char-constants -Werror
CFLAGS      := -std=c11 $(WARNINGS) -fvisibility=hidden -mmacosx-version-min=$(MIN_MACOS) -ffile-prefix-map=$(CURDIR)=driver
LDFLAGS     := -framework CoreAudio -framework CoreFoundation
SANITIZE    := -fsanitize=address,undefined -fno-sanitize-recover=undefined
SOURCES     := AudioRouterDriver.c AudioRouterDriver.h Info.plist Makefile

.PHONY: all test clean

all: $(BUNDLE)

$(BUNDLE): $(SOURCES)
	rm -rf $@
	mkdir -p $@/Contents/MacOS
	cp Info.plist $@/Contents/Info.plist
	$(CC) $(CFLAGS) -O2 -arch arm64 -arch x86_64 -bundle $(LDFLAGS) -o $@/Contents/MacOS/$(NAME) AudioRouterDriver.c
	codesign --force --sign - --timestamp=none $@
	codesign --verify --strict $@

$(SAN_BUNDLE): $(SOURCES)
	rm -rf $@
	mkdir -p $@/Contents/MacOS
	cp Info.plist $@/Contents/Info.plist
	$(CC) $(CFLAGS) $(SANITIZE) -O1 -g -bundle $(LDFLAGS) -o $@/Contents/MacOS/$(NAME) AudioRouterDriver.c
	codesign --force --sign - --timestamp=none $@

$(BUILD)/driver_test: tests/driver_test.c AudioRouterDriver.h Makefile | $(BUNDLE)
	$(CC) $(CFLAGS) -O1 -g $(LDFLAGS) -o $@ tests/driver_test.c

$(BUILD)/driver_test_san: tests/driver_test.c AudioRouterDriver.h Makefile | $(SAN_BUNDLE)
	$(CC) $(CFLAGS) $(SANITIZE) -O1 -g $(LDFLAGS) -o $@ tests/driver_test.c

test: $(BUNDLE) $(SAN_BUNDLE) $(BUILD)/driver_test $(BUILD)/driver_test_san
	plutil -lint -s Info.plist
	test "$$(nm -gUj $(BUNDLE)/Contents/MacOS/$(NAME) | grep -v ':' | sort -u | grep .)" = "_AudioRouterDriver_Create"
	$(BUILD)/driver_test $(BUNDLE)
	$(BUILD)/driver_test_san $(SAN_BUNDLE)

clean:
	rm -rf $(BUNDLE) $(BUILD)/sanitized $(BUILD)/driver_test $(BUILD)/driver_test_san $(BUILD)/*.dSYM
