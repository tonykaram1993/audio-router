# Builds and runs the tests of the real time part: plain, with memory checks and with
# thread checks. Run with -j to do them side by side.

BUILD    := ../../build
SOURCE   := ../../Sources/RouterRT
FILES    := rt_test.c $(SOURCE)/router_rt.c
HEADERS  := $(SOURCE)/include/router_rt.h Makefile
CFLAGS   := -std=c11 -Wall -Wextra -Wshadow -Werror -mmacosx-version-min=15.0 -I$(SOURCE)/include -framework CoreAudio

.PHONY: test plain memory threads
test: plain memory threads

plain: $(BUILD)/rt_test
	$<
memory: $(BUILD)/rt_test_memory
	$< > /dev/null
	$< threads
threads: $(BUILD)/rt_test_threads
	$< threads

$(BUILD)/rt_test: $(FILES) $(HEADERS)
	@mkdir -p $(BUILD)
	xcrun clang $(CFLAGS) -O2 -o $@ $(FILES)
$(BUILD)/rt_test_memory: $(FILES) $(HEADERS)
	@mkdir -p $(BUILD)
	xcrun clang $(CFLAGS) -O2 -g -fsanitize=address,undefined -fno-sanitize-recover=undefined -o $@ $(FILES)
$(BUILD)/rt_test_threads: $(FILES) $(HEADERS)
	@mkdir -p $(BUILD)
	xcrun clang $(CFLAGS) -O1 -g -fsanitize=thread -o $@ $(FILES)
