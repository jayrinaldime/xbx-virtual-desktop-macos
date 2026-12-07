APP_NAME := SpatialVirtualDesktop
BUILD_DIR := build
OBJ_DIR := $(BUILD_DIR)/obj
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME).app
APP_CONTENTS := $(APP_BUNDLE)/Contents
APP_MACOS := $(APP_CONTENTS)/MacOS
APP_RESOURCES := $(APP_CONTENTS)/Resources
APP_BIN := $(APP_MACOS)/$(APP_NAME)

TARGET_ARCH := arm64
MIN_MACOS := 13.0
SWIFT_TARGET := $(TARGET_ARCH)-apple-macos$(MIN_MACOS)

XREAL_DIR := deps/xbx-driver-macos
XREAL_INC := $(XREAL_DIR)/include
XREAL_LIB := $(XREAL_DIR)/build/libxreal_xbx.a

BRIDGING_HEADER := src/bridge/Bridging-Header.h

CC := clang
CXX := clang++
SWIFTC := swiftc

COMMON_C_FLAGS := -arch $(TARGET_ARCH) -mmacosx-version-min=$(MIN_MACOS) -O2 -Wall -Wextra -Wshadow -Isrc/bridge -I$(XREAL_INC)
OBJC_FLAGS := $(COMMON_C_FLAGS) -fobjc-arc
OBJCXX_FLAGS := $(COMMON_C_FLAGS) -std=c++17 -fobjc-arc
CXX_FLAGS := $(COMMON_C_FLAGS) -std=c++17

FRAMEWORKS := \
	-framework AppKit \
	-framework Carbon \
	-framework Foundation \
	-framework CoreGraphics \
	-framework CoreVideo \
	-framework CoreMedia \
	-framework Metal \
	-framework MetalKit \
	-framework QuartzCore \
	-framework ScreenCaptureKit \
	-framework IOKit \
	-framework CoreFoundation \
	-framework SwiftUI \
	-framework Security

OBJC_SRCS := $(wildcard src/bridge/*.m)
OBJCXX_SRCS := $(wildcard src/bridge/*.mm)
CPP_SRCS := $(wildcard src/bridge/*.cpp)
METAL_SRCS := $(wildcard src/render/*.metal)

SWIFT_LIB_SRCS := \
	$(wildcard src/profiles/*.swift) \
	$(wildcard src/display/*.swift) \
	$(wildcard src/input/*.swift) \
	$(wildcard src/render/*.swift)
SWIFT_APP_LIB_SRCS := $(filter-out src/app/main.swift,$(wildcard src/app/*.swift))
SWIFT_APP_SRCS := $(SWIFT_APP_LIB_SRCS) src/app/main.swift
SWIFT_ALL_SRCS := $(SWIFT_LIB_SRCS) $(SWIFT_APP_SRCS)

OBJC_OBJS := $(patsubst src/bridge/%.m,$(OBJ_DIR)/m_%.o,$(OBJC_SRCS))
OBJCXX_OBJS := $(patsubst src/bridge/%.mm,$(OBJ_DIR)/mm_%.o,$(OBJCXX_SRCS))
CPP_OBJS := $(patsubst src/bridge/%.cpp,$(OBJ_DIR)/cpp_%.o,$(CPP_SRCS))
BRIDGE_OBJS := $(OBJC_OBJS) $(OBJCXX_OBJS) $(CPP_OBJS)

TEST_CPP_SRCS := $(wildcard tests/*.cpp)
TEST_SWIFT_SRCS := $(wildcard tests/*.swift)
TEST_CPP_BIN := $(BUILD_DIR)/test_cpp
TEST_SWIFT_BIN := $(BUILD_DIR)/test_swift

.PHONY: all build driver package format lint test clean

all: build

$(BUILD_DIR) $(OBJ_DIR) $(APP_MACOS) $(APP_RESOURCES):
	@mkdir -p $@

$(OBJ_DIR)/m_%.o: src/bridge/%.m | $(OBJ_DIR)
	$(CC) $(OBJC_FLAGS) -c $< -o $@

$(OBJ_DIR)/mm_%.o: src/bridge/%.mm | $(OBJ_DIR)
	$(CXX) $(OBJCXX_FLAGS) -c $< -o $@

$(OBJ_DIR)/cpp_%.o: src/bridge/%.cpp | $(OBJ_DIR)
	$(CXX) $(CXX_FLAGS) -c $< -o $@

build: $(APP_BIN)

$(APP_BIN): $(BRIDGE_OBJS) $(SWIFT_ALL_SRCS) $(BRIDGING_HEADER) $(XREAL_LIB) Info.plist $(METAL_SRCS) | $(APP_MACOS) $(APP_RESOURCES)
	$(SWIFTC) -target $(SWIFT_TARGET) -O \
		-import-objc-header $(BRIDGING_HEADER) \
		-I src/bridge -I $(XREAL_INC) \
		$(SWIFT_ALL_SRCS) $(BRIDGE_OBJS) $(XREAL_LIB) \
		-lc++ $(FRAMEWORKS) \
		-o $(APP_BIN)
	@cp Info.plist $(APP_CONTENTS)/Info.plist
	@if [ -n "$(METAL_SRCS)" ]; then \
		cp $(METAL_SRCS) $(APP_RESOURCES)/; \
		if xcrun -f metal >/dev/null 2>&1 && xcrun metal --version >/dev/null 2>&1; then \
			xcrun metal -c $(METAL_SRCS) -o $(BUILD_DIR)/Shaders.air && \
			xcrun metallib $(BUILD_DIR)/Shaders.air -o $(APP_RESOURCES)/default.metallib; \
		else \
			echo "[build] Metal CLI toolchain not installed; bundled Shaders.metal for runtime Metal compilation."; \
		fi; \
	fi
	@codesign --force --deep --sign - $(APP_BUNDLE)

$(TEST_CPP_BIN): $(TEST_CPP_SRCS) $(BRIDGE_OBJS) $(XREAL_LIB) | $(BUILD_DIR)
	$(CXX) $(CXX_FLAGS) -Itests $(TEST_CPP_SRCS) $(BRIDGE_OBJS) $(XREAL_LIB) $(FRAMEWORKS) -o $@

$(TEST_SWIFT_BIN): $(TEST_SWIFT_SRCS) $(SWIFT_LIB_SRCS) $(SWIFT_APP_LIB_SRCS) $(BRIDGE_OBJS) $(BRIDGING_HEADER) $(XREAL_LIB) | $(BUILD_DIR)
	$(SWIFTC) -target $(SWIFT_TARGET) -O \
		-import-objc-header $(BRIDGING_HEADER) \
		-I src/bridge -I $(XREAL_INC) \
		$(SWIFT_LIB_SRCS) $(SWIFT_APP_LIB_SRCS) $(TEST_SWIFT_SRCS) $(BRIDGE_OBJS) $(XREAL_LIB) \
		-lc++ $(FRAMEWORKS) \
		-o $@

test: $(TEST_CPP_BIN) $(TEST_SWIFT_BIN)
	@echo "=== Running C++17 Unit Tests ==="
	@$(TEST_CPP_BIN)
	@echo "=== Running Swift Unit Tests ==="
	@$(TEST_SWIFT_BIN)

format:
	xcrun swift-format format -i --recursive --configuration .swift-format src tests

lint:
	xcrun swift-format lint --strict --recursive --configuration .swift-format src tests

clean:
	rm -rf $(BUILD_DIR)

driver: $(XREAL_LIB)

$(XREAL_LIB):
	@$(MAKE) -C $(XREAL_DIR) build/libxreal_xbx.a

package: build
	@mkdir -p dist
	@rm -f dist/$(APP_NAME)-macos-$(TARGET_ARCH).dmg dist/$(APP_NAME)-macos-$(TARGET_ARCH).zip
	@STAGE=$$(mktemp -d); \
	cp -R $(APP_BUNDLE) "$$STAGE/"; \
	ln -s /Applications "$$STAGE/Applications"; \
	cp USER_MANUAL.md LICENSE "$$STAGE/"; \
	hdiutil create -volname "$(APP_NAME)" -srcfolder "$$STAGE" -ov -format UDZO "dist/$(APP_NAME)-macos-$(TARGET_ARCH).dmg" >/dev/null; \
	(cd "$$STAGE" && zip -rq "$(CURDIR)/dist/$(APP_NAME)-macos-$(TARGET_ARCH).zip" $(APP_NAME).app USER_MANUAL.md LICENSE); \
	rm -rf "$$STAGE"
	@ls -lh dist/
