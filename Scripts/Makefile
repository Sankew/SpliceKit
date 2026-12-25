# Recipes use checkout-relative paths. Run them from the root even for make -C Scripts.
ifeq ($(abspath $(lastword $(MAKEFILE_LIST))),$(CURDIR)/Makefile)
requested_goals := $(or $(MAKECMDGOALS),all)
.PHONY: $(requested_goals) run-from-root
$(requested_goals): run-from-root ;
run-from-root:
	$(MAKE) -C .. -f Scripts/Makefile $(MAKECMDGOALS)
else

CC = clang
ARCHS = -arch arm64 -arch x86_64
MACOSX_DEPLOYMENT_TARGET = 14.0
MIN_VERSION = -mmacosx-version-min=$(MACOSX_DEPLOYMENT_TARGET)
FRAMEWORKS = -framework Foundation -framework AppKit -framework AVFoundation -framework AudioToolbox -framework CoreMedia -framework CoreMIDI -framework Speech -framework CoreServices -framework CoreImage -framework Metal -framework MetalKit -framework QuartzCore -framework Vision -framework ScreenCaptureKit
MODULE_CACHE_DIR = $(BUILD_DIR)/ModuleCache
OBJC_FLAGS = -fobjc-arc -fmodules -fmodules-cache-path="$(abspath $(MODULE_CACHE_DIR))"
OBJCXX_FLAGS = $(OBJC_FLAGS) -std=c++17
DEBUG_FLAGS = -g
LINKER_FLAGS = -undefined dynamic_lookup -dynamiclib
CPP_LIBS = -lc++
INSTALL_NAME = -install_name @rpath/SpliceKit.framework/Versions/A/SpliceKit
CONFIGURATION ?= Release
VERSION_FILE = $(BUILD_DIR)/SpliceKit.version
FRAMEWORK_INFO = $(BUILD_DIR)/SpliceKit-Info.plist
VERSION_DEFINE = "-DSPLICEKIT_VERSION=\"$$(cat "$(VERSION_FILE)")\""
# Xcode supplies resolved settings in the build phase. Standalone make asks the same target.
READ_BUILD_SETTING = xcodebuild -project Patcher/SpliceKit.xcodeproj -target SpliceKit \
	-configuration "$(CONFIGURATION)" -showBuildSettings -json \
	| plutil -extract 0.buildSettings.$(1) raw -o - -
ifdef MARKETING_VERSION
READ_MARKETING_VERSION = printf '%s\n' "$$MARKETING_VERSION"
else
READ_MARKETING_VERSION = $(call READ_BUILD_SETTING,MARKETING_VERSION)
endif
ifneq ($(origin CURRENT_PROJECT_VERSION),undefined)
READ_PROJECT_VERSION = printf '%s\n' "$$CURRENT_PROJECT_VERSION"
else
READ_PROJECT_VERSION = $(call READ_BUILD_SETTING,CURRENT_PROJECT_VERSION)
endif
DSYM = $(OUTPUT).dSYM

# RoleBus.m includes the other mixer implementation files in one translation unit.
ROLE_MIXER = Sources/RolesBasedMixer
OBJC_SOURCES = $(wildcard Sources/*.m) $(ROLE_MIXER)/RoleBus.m
OBJCXX_SOURCES = $(wildcard Sources/*.mm)
OBJS = $(patsubst Sources/%.m,$(BUILD_DIR)/obj/%.o,$(OBJC_SOURCES)) \
	$(patsubst Sources/%.mm,$(BUILD_DIR)/obj/%.o,$(OBJCXX_SOURCES))

BUILD_DIR = build
OUTPUT = $(BUILD_DIR)/SpliceKit

# Upstream Lua release and its published SHA-256 (https://www.lua.org/ftp/).
LUA_VERSION = 5.4.9
LUA_SHA256 = 2335b6c582a52654f94612bf10d2f4672805d05329aa6568b1d8cd9e5c6fb8e6
LUA_URL ?= https://www.lua.org/ftp/lua-$(LUA_VERSION).tar.gz
LUA_DIR = $(BUILD_DIR)/lua-$(LUA_VERSION)/src
LUA_LIB = $(LUA_DIR)/liblua.a
LUA_LICENSE = $(BUILD_DIR)/Lua-LICENSE.txt

# Only an explicit target or one unambiguous managed copy may be deployed.
# Leave the final identity and running checks to the publisher under the shared lock.
export MODDED_APP
ENTITLEMENTS = Patcher/SpliceKit/Resources/entitlements.plist
DEPLOY_PYTHON ?= python3

SILENCE_DETECTOR = $(BUILD_DIR)/silence-detector
STRUCTURE_ANALYZER = $(BUILD_DIR)/structure-analyzer
BEAT_DETECTOR = $(BUILD_DIR)/beat-detector
MIXER_APP = $(BUILD_DIR)/SpliceKitMixer
MIXER_BRIDGE_TEST = $(BUILD_DIR)/test-mixer-bridge
SWIFT_TOOLS = $(SILENCE_DETECTOR) $(STRUCTURE_ANALYZER) $(BEAT_DETECTOR) $(MIXER_APP)
AUDIO_BUS_PROBE_DIR = Tools/audio-bus-probe-au
AUDIO_BUS_PROBE_COMPONENT = $(BUILD_DIR)/SpliceKitAudioBusProbe.component
AUDIO_BUS_PROBE_BINARY = $(AUDIO_BUS_PROBE_COMPONENT)/Contents/MacOS/SpliceKitAudioBusProbe
AUDIO_BUS_PROBE_INFO = $(AUDIO_BUS_PROBE_DIR)/Info.plist
AUDIO_BUS_PROBE_SOURCE = $(AUDIO_BUS_PROBE_DIR)/SpliceKitAudioBusProbe.c
AUDIO_BUS_PROBE_INSTALL_DIR = $(HOME)/Library/Audio/Plug-Ins/Components

# --- VP9 codec bundle (Plugins/VP9 → FCP.app/Contents/PlugIns/Codecs) --------
VP9_SOURCE_DIR = Plugins/VP9/Sources
VP9_PRIVATE_DIR = $(VP9_SOURCE_DIR)/Private
VP9_BUILD_DIR = $(BUILD_DIR)/vp9
VP9_DECODER_BUNDLE = $(VP9_BUILD_DIR)/Codecs/SpliceKitVP9Decoder.bundle
VP9_DECODER_EXEC = $(VP9_DECODER_BUNDLE)/Contents/MacOS/SpliceKitVP9Decoder
VP9_DECODER_INFO = Plugins/VP9/Codecs/SpliceKitVP9Decoder.bundle/Contents/Info.plist
VP9_DECODER_SOURCES = $(VP9_SOURCE_DIR)/VP9VideoDecoder.mm
VP9_FRAMEWORKS = -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox
VP9_CFLAGS = $(ARCHS) $(MIN_VERSION) $(OBJCXX_FLAGS) $(DEBUG_FLAGS) -fvisibility=hidden -I $(VP9_SOURCE_DIR) -I $(VP9_PRIVATE_DIR)
VP9_LDFLAGS = -bundle $(CPP_LIBS)

# --- MKV/WebM format reader (Plugins/MKV → FCP.app/Contents/PlugIns/FormatReaders) ---
MKV_SOURCE_DIR = Plugins/MKV/Sources
MKV_PRIVATE_DIR = $(MKV_SOURCE_DIR)/Private
MKV_LIBWEBM_DIR = $(MKV_SOURCE_DIR)/libwebm
MKV_BUILD_DIR = $(BUILD_DIR)/mkv
MKV_IMPORT_BUNDLE = $(MKV_BUILD_DIR)/FormatReaders/SpliceKitMKVImport.bundle
MKV_IMPORT_EXEC = $(MKV_IMPORT_BUNDLE)/Contents/MacOS/SpliceKitMKVImport
MKV_IMPORT_INFO = Plugins/MKV/FormatReaders/SpliceKitMKVImport.bundle/Contents/Info.plist
MKV_IMPORT_SOURCES = $(MKV_SOURCE_DIR)/MKVCommon.mm \
                      $(MKV_SOURCE_DIR)/MKVFormatReader.mm \
                      $(MKV_LIBWEBM_DIR)/mkvparser/mkvparser.cc \
                      $(MKV_LIBWEBM_DIR)/mkvparser/mkvreader.cc
MKV_FRAMEWORKS = -framework Foundation -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework MediaToolbox -framework AudioToolbox
# libwebm uses its own exceptions/assert flow; keep default C++ settings but
# disable ObjC ARC for the .mm so we can freely mix with C++ heap types.
MKV_CFLAGS = $(ARCHS) $(MIN_VERSION) -fno-objc-arc -fmodules -fmodules-cache-path="$(abspath $(MODULE_CACHE_DIR))" -std=c++17 $(DEBUG_FLAGS) -fvisibility=hidden -Wno-deprecated-declarations -I $(MKV_SOURCE_DIR) -I $(MKV_PRIVATE_DIR) -I $(MKV_LIBWEBM_DIR)
MKV_LDFLAGS = -bundle $(CPP_LIBS)

.PHONY: all clean deploy launch recover-deploy tools url-import-tools audio-bus-probe install-audio-bus-probe uninstall-audio-bus-probe symbols vp9-prototype mkv-prototype mcp-setup mcp-doctor

all: $(OUTPUT) $(LUA_LICENSE) mixer-resources

.PHONY: mixer-resources
mixer-resources: $(ROLE_MIXER)/LICENSE $(ROLE_MIXER)/manual/index.html $(ROLE_MIXER)/manual/hardware.html | $(BUILD_DIR)
	@rsync -rt --delete --delete-excluded --include='/LICENSE' --include='/manual/' \
		--include='/manual/index.html' --include='/manual/hardware.html' \
		--include='/manual/img/' --include='/manual/img/*.jpg' \
		--exclude='*' "$(ROLE_MIXER)/" "$(BUILD_DIR)/RolesBasedMixer/"

.PHONY: test-native test-plugins test-runtime test-bridge test-captions test-lua test-silence test-task-output test-mixer-bridge test-roles-based-mixer
test-native: test-plugins test-runtime test-bridge test-captions test-lua test-silence test-task-output test-mixer-bridge test-roles-based-mixer

test-roles-based-mixer:
	@if /usr/bin/arch -arm64 /usr/bin/true 2>/dev/null; then \
		bash $(ROLE_MIXER)/tests/run.sh; \
	else \
		echo "Skipping Roles Based Mixer tests (Apple silicon required)"; \
	fi

test-mixer-bridge: $(MIXER_BRIDGE_TEST)
	$(TEST_RUNNER) "$(MIXER_BRIDGE_TEST)"

test-task-output: | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework Foundation \
		Tests/task_output.m -o "$(BUILD_DIR)/test-task-output"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-task-output"

test-silence: | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework Foundation \
		Tests/silence_helper.m -o "$(BUILD_DIR)/test-silence"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-silence"

test-lua: $(LUA_LIB)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework AppKit -framework CoreServices \
		-undefined dynamic_lookup -I $(LUA_DIR) Tests/lua_lifecycle.m $(LUA_LIB) -o "$(BUILD_DIR)/test-lua"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-lua"

# Include the handlers without the dylib's launch constructor or UI modules.
test-bridge: | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) $(FRAMEWORKS) -Wl,-dead_strip -undefined dynamic_lookup \
		Tests/native_bridge.m Sources/SpliceKitSwizzle.m -o "$(BUILD_DIR)/test-bridge"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-bridge"

test-captions: | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) $(FRAMEWORKS) -Wl,-dead_strip -undefined dynamic_lookup \
		Tests/caption_rules.m Sources/SpliceKitSwizzle.m -o "$(BUILD_DIR)/test-captions"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-captions"

test-runtime: | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework AppKit \
		Tests/runtime_lifecycle.m Sources/SpliceKitSwizzle.m -o "$(BUILD_DIR)/test-runtime"
	$(TEST_RUNNER) "$(BUILD_DIR)/test-runtime"

# Isolate the fixture plugins from the user's Application Support directory.
# Set TEST_RUNNER="arch -x86_64" to run the Intel slice under Rosetta.
test-plugins: | $(BUILD_DIR)
	@set -eu; tmp=$$(mktemp -d "$(BUILD_DIR)/plugins.XXXXXX"); trap 'rm -rf "$$tmp"' EXIT; \
		$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework Foundation -dynamiclib Tests/plugin_probe.m -o "$$tmp/probe.dylib"; \
		$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) -framework Foundation Tests/plugin_loader.m -o "$$tmp/loader"; \
		$(TEST_RUNNER) "$$tmp/loader" "$$PWD/$$tmp"

.PHONY: FORCE

# Only change the timestamp when the effective version changes, including Xcode build overrides.
$(VERSION_FILE): FORCE | $(BUILD_DIR)
	@set -eu; version=$$($(READ_MARKETING_VERSION)); \
		test -n "$$version" || { echo "Missing Xcode MARKETING_VERSION" >&2; exit 1; }; \
		tmp=$$(mktemp "$@.XXXXXX"); trap 'rm -f "$$tmp"' EXIT; \
		printf '%s\n' "$$version" > "$$tmp"; \
		if ! cmp -s "$$tmp" "$@"; then mv "$$tmp" "$@"; fi

symbols: $(DSYM)

tools: $(SWIFT_TOOLS)

audio-bus-probe: $(AUDIO_BUS_PROBE_BINARY)
	@echo "Built: $(AUDIO_BUS_PROBE_COMPONENT)"

$(AUDIO_BUS_PROBE_BINARY): $(AUDIO_BUS_PROBE_SOURCE) $(AUDIO_BUS_PROBE_INFO) | $(BUILD_DIR)
	@mkdir -p "$(AUDIO_BUS_PROBE_COMPONENT)/Contents/MacOS"
	@cp "$(AUDIO_BUS_PROBE_INFO)" "$(AUDIO_BUS_PROBE_COMPONENT)/Contents/Info.plist"
	$(CC) $(ARCHS) $(MIN_VERSION) -std=c11 -O2 -Wall -Wextra -Wno-deprecated-declarations \
		-fvisibility=hidden -dynamiclib \
		-framework AudioToolbox -framework AudioUnit -framework CoreAudio -framework CoreFoundation -framework CoreServices \
		"$(AUDIO_BUS_PROBE_SOURCE)" -o "$(AUDIO_BUS_PROBE_BINARY)"
	@codesign --force --sign - "$(AUDIO_BUS_PROBE_COMPONENT)" >/dev/null

install-audio-bus-probe: audio-bus-probe
	@mkdir -p "$(AUDIO_BUS_PROBE_INSTALL_DIR)"
	@rm -rf "$(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component"
	@cp -R "$(AUDIO_BUS_PROBE_COMPONENT)" "$(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component"
	@codesign --force --sign - "$(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component" >/dev/null
	@killall -9 AudioComponentRegistrar >/dev/null 2>&1 || true
	@echo "Installed: $(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component"

uninstall-audio-bus-probe:
	@rm -rf "$(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component"
	@killall -9 AudioComponentRegistrar >/dev/null 2>&1 || true
	@echo "Uninstalled: $(AUDIO_BUS_PROBE_INSTALL_DIR)/SpliceKitAudioBusProbe.component"

# ---------------------------------------------------------------------------
# Native stdio MCP server
# ---------------------------------------------------------------------------
MCP_OUTPUT = $(BUILD_DIR)/mcp
MCP_BINARY = $(MCP_OUTPUT)/splicekit-mcp
# Set HELPER_ARCHS=arm64 for a faster local build. Releases need both.
HELPER_ARCHS ?=
MCP_ARCHS = $(or $(strip $(HELPER_ARCHS)),arm64 x86_64)
empty =
# One product per architecture set, so switching never reuses the wrong one.
MCP_PRODUCT = $(BUILD_DIR)/mcp-products/$(subst $(empty) $(empty),-,$(MCP_ARCHS))/splicekit-mcp
MCP_BUILD = swift build --package-path MCP --product splicekit-mcp --configuration release $(addprefix --arch ,$(MCP_ARCHS)) --only-use-versions-from-resolved-file
MCP_CATALOG = MCP/Sources/SpliceKitMCP/Catalog.json

.PHONY: mcp-server
mcp-server: $(MCP_PRODUCT) $(MCP_OUTPUT)/Catalog.json
	@cmp -s "$<" "$(MCP_BINARY)" || cp "$<" "$(MCP_BINARY)"
	@rm -f "$(MCP_OUTPUT)/otio_adapter.py" "$(MCP_OUTPUT)/server.py"

$(MCP_OUTPUT): | $(BUILD_DIR)
	@mkdir -p "$@"

$(MCP_PRODUCT): MCP/Package.swift MCP/Package.resolved $(wildcard MCP/Sources/SpliceKitMCP/*.swift) $(MCP_CATALOG) MCP/Sources/SpliceKitMCP Scripts/Makefile | $(BUILD_DIR)
	$(MCP_BUILD)
	@mkdir -p "$(@D)"
	@cp "$$($(MCP_BUILD) --show-bin-path)/splicekit-mcp" "$@"

$(MCP_OUTPUT)/Catalog.json: $(MCP_CATALOG) | $(MCP_OUTPUT)
	@cp "$<" "$@"

mcp-setup: mcp-server
	@echo "MCP command: $(abspath $(MCP_BINARY))"

mcp-doctor:
	@test -x "$(MCP_BINARY)" || { echo "Build the server in Xcode or run make -f Scripts/Makefile mcp-setup."; exit 1; }
	@"$(MCP_BINARY)" --check
	@/usr/bin/plutil -extract mcpServers.splicekit.command raw -o - .mcp.json
	@if /usr/sbin/lsof -nP -iTCP:9876 -sTCP:LISTEN >/dev/null 2>&1; then \
		echo "FCP bridge is listening on port 9876."; \
	else \
		echo "Launch the patched Final Cut Pro to connect editing tools."; \
	fi

url-import-tools:
	@"$(DEPLOY_PYTHON)" Scripts/deploy.py helpers

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/obj $(BUILD_DIR)/obj/RolesBasedMixer: | $(BUILD_DIR)
	@mkdir -p "$@"

$(SILENCE_DETECTOR): Tools/silence-detector.swift
$(STRUCTURE_ANALYZER): Tools/structure-analyzer.swift
$(BEAT_DETECTOR): Tools/beat-detector.swift
$(MIXER_APP): $(wildcard Tools/mixer-app/*.swift)
$(MIXER_BRIDGE_TEST): Tools/mixer-app/SpliceKitBridge.swift Tools/mixer-app/MixerModel.swift Tests/mixer_bridge.swift
$(MIXER_APP) $(MIXER_BRIDGE_TEST): SWIFT_FLAGS = -parse-as-library

$(SWIFT_TOOLS) $(MIXER_BRIDGE_TEST): Scripts/Makefile | $(BUILD_DIR)
	@set -eu; tmp=$$(mktemp -d "$@.XXXXXX"); trap 'rm -rf "$$tmp"' EXIT; \
		for arch in $(filter-out -arch,$(ARCHS)); do \
			swiftc -O $(SWIFT_FLAGS) -target "$$arch-apple-macosx$(MACOSX_DEPLOYMENT_TARGET)" \
				$(filter %.swift,$^) -o "$$tmp/$$arch"; \
		done; \
		lipo -create "$$tmp"/* -output "$@"
	@echo "Built: $@"

# Publish the source tree only after the entire archive has been verified.
$(LUA_DIR)/lua.h: | $(BUILD_DIR)
	@set -eu; tmp=$$(mktemp -d "$(BUILD_DIR)/lua-src.XXXXXX"); \
		trap 'rm -rf "$$tmp"' EXIT; \
		curl -fsSL --retry 3 "$(LUA_URL)" -o "$$tmp/lua.tar.gz"; \
		(cd "$$tmp" && printf '%s  lua.tar.gz\n' "$(LUA_SHA256)" | shasum -a 256 -c -); \
		tar -xzf "$$tmp/lua.tar.gz" -C "$$tmp"; \
		touch "$$tmp/lua-$(LUA_VERSION)/src/lua.h"; \
		mv "$$tmp/lua-$(LUA_VERSION)" "$(BUILD_DIR)/" || test -f "$@"

$(LUA_LIB): $(LUA_DIR)/lua.h
	@set -e; cd "$(LUA_DIR)"; set --; \
		for source in *.c; do \
			case "$$source" in lua.c|luac.c) continue ;; esac; \
			$(CC) $(ARCHS) $(MIN_VERSION) -DLUA_USE_MACOSX -O2 -Wall -c "$$source"; \
			set -- "$$@" "$${source%.c}.o"; \
		done; \
		libtool -static -o liblua.a "$$@"
	@echo "Built: $(LUA_LIB)"

# Lua publishes its license as a comment in the verified release header.
$(LUA_LICENSE): $(LUA_DIR)/lua.h
	@set -eu; tmp=$$(mktemp "$@.XXXXXX"); trap 'rm -f "$$tmp"' EXIT; \
		awk '/^\* Copyright \(C\).*Lua\.org/ { notice = 1 } \
		     notice && /^\*\*+\// { exit } \
		     notice { sub(/^\* ?/, ""); print } \
		     END { if (!notice) exit 1 }' "$<" > "$$tmp"; \
		mv "$$tmp" "$@"

$(BUILD_DIR)/obj/SpliceKit.o $(BUILD_DIR)/obj/SpliceKitServer.o $(BUILD_DIR)/obj/SpliceKitDebugUI.o: Sources/SpliceKitMenuResolver.h
$(BUILD_DIR)/obj/SpliceKit.o $(BUILD_DIR)/obj/RolesBasedMixer/RoleBus.o: $(ROLE_MIXER)/RoleBus.h
$(BUILD_DIR)/obj/RolesBasedMixer/RoleBus.o: $(wildcard $(ROLE_MIXER)/RoleBus*.m) | $(BUILD_DIR)/obj/RolesBasedMixer
$(BUILD_DIR)/obj/SpliceKitLua.o: $(LUA_DIR)/lua.h
$(BUILD_DIR)/obj/SpliceKitTimelineEdits.o $(BUILD_DIR)/obj/SpliceKitServer.o \
$(BUILD_DIR)/obj/SpliceKitCommandPalette.o $(BUILD_DIR)/obj/SpliceKitTranscriptPanel.o: Sources/SpliceKitTimelineEdits.h
$(BUILD_DIR)/obj/SpliceKitServer.o: Sources/SpliceKitTimelineActions.h Sources/SpliceKitAgentActions.h
$(BUILD_DIR)/obj/SpliceKitCommandPalette.o: Sources/SpliceKitSilenceDetector.h Sources/SpliceKitTaskOutput.h Sources/SpliceKitPalettePreview.h
$(BUILD_DIR)/obj/SpliceKitTranscriptPanel.o $(BUILD_DIR)/obj/SpliceKitTranscriptDiagnostics.o: Sources/SpliceKitTaskOutput.h
$(BUILD_DIR)/obj/SpliceKitURLImport.o: Sources/SpliceKitTaskOutput.h
$(BUILD_DIR)/obj/SpliceKitServer.o $(BUILD_DIR)/obj/SpliceKitWindowCapture.o: Sources/SpliceKitWindowCapture.h

$(BUILD_DIR)/obj/%.o: Sources/%.m Sources/SpliceKit.h $(VERSION_FILE) | $(BUILD_DIR)/obj
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJC_FLAGS) $(DEBUG_FLAGS) $(VERSION_DEFINE) \
		-I Sources -I $(LUA_DIR) -c $< -o $@

$(BUILD_DIR)/obj/%.o: Sources/%.mm Sources/SpliceKit.h $(VERSION_FILE) | $(BUILD_DIR)/obj
	$(CC) $(ARCHS) $(MIN_VERSION) $(OBJCXX_FLAGS) $(DEBUG_FLAGS) $(VERSION_DEFINE) \
		-I Sources -I $(LUA_DIR) -c $< -o $@

$(OUTPUT): $(OBJS) $(LUA_LIB) Sources | $(BUILD_DIR)
	$(CC) $(ARCHS) $(MIN_VERSION) $(FRAMEWORKS) $(LINKER_FLAGS) \
		$(INSTALL_NAME) $(OBJS) $(LUA_LIB) $(CPP_LIBS) -o $(OUTPUT)
	@# -undefined dynamic_lookup lets calls into FCP internals resolve at load time,
	@# but unresolved bridge and timeline helpers can crash FCP during initialization.
	@undef="$$(nm -u $(OUTPUT) | awk '/^_(SpliceKit_|SKEdit|SKBatchSummary)/ {print $$NF}' | sort -u)"; \
	if [ -n "$$undef" ]; then \
		echo "ERROR: undefined SpliceKit symbols in $(OUTPUT):" >&2; \
		echo "$$undef" | sed 's/^/  /' >&2; \
		echo "Check the implementations in Sources/." >&2; \
		rm -f $(OUTPUT); \
		exit 1; \
	fi
	@echo "Built: $(OUTPUT)"
	@file $(OUTPUT)

$(DSYM): $(OUTPUT)
	dsymutil "$(OUTPUT)" -o "$(DSYM)"
	@echo "Built: $(DSYM)"

clean:
	rm -rf $(BUILD_DIR)

$(VP9_DECODER_EXEC): $(VP9_DECODER_SOURCES) $(VP9_DECODER_INFO) | $(BUILD_DIR)
	@mkdir -p "$(VP9_DECODER_BUNDLE)/Contents/MacOS"
	@cp "$(VP9_DECODER_INFO)" "$(VP9_DECODER_BUNDLE)/Contents/Info.plist"
	$(CC) $(VP9_CFLAGS) $(VP9_FRAMEWORKS) $(VP9_DECODER_SOURCES) $(VP9_LDFLAGS) -o "$(VP9_DECODER_EXEC)"
	@codesign --force --sign - "$(VP9_DECODER_BUNDLE)" >/dev/null
	@echo "Built: $(VP9_DECODER_BUNDLE)"

vp9-prototype: $(VP9_DECODER_EXEC)
	@echo "Staged: $(VP9_BUILD_DIR)"

$(MKV_IMPORT_EXEC): $(MKV_IMPORT_SOURCES) $(MKV_IMPORT_INFO) | $(BUILD_DIR)
	@mkdir -p "$(MKV_IMPORT_BUNDLE)/Contents/MacOS"
	@cp "$(MKV_IMPORT_INFO)" "$(MKV_IMPORT_BUNDLE)/Contents/Info.plist"
	$(CC) $(MKV_CFLAGS) $(MKV_FRAMEWORKS) $(MKV_IMPORT_SOURCES) $(MKV_LDFLAGS) -o "$(MKV_IMPORT_EXEC)"
	@codesign --force --sign - "$(MKV_IMPORT_BUNDLE)" >/dev/null
	@echo "Built: $(MKV_IMPORT_BUNDLE)"

mkv-prototype: $(MKV_IMPORT_EXEC)
	@echo "Staged: $(MKV_BUILD_DIR)"

# Resolve both fields before modifying the installed copy. The patcher checks both.
$(FRAMEWORK_INFO): $(VERSION_FILE) FORCE
	@set -eu; build=$$($(READ_PROJECT_VERSION)); \
		case "$$build" in ''|*[!0-9]*) echo "Invalid Xcode CURRENT_PROJECT_VERSION" >&2; exit 1 ;; esac; \
		dir=$$(mktemp -d "$@.XXXXXX"); trap 'rm -rf "$$dir"' EXIT; tmp="$$dir/Info.plist"; \
		plutil -create xml1 "$$tmp"; \
		plutil -insert CFBundleIdentifier -string com.splicekit.SpliceKit "$$tmp"; \
		plutil -insert CFBundleName -string SpliceKit "$$tmp"; \
		plutil -insert CFBundleShortVersionString -string "$$(cat "$(VERSION_FILE)")" "$$tmp"; \
		plutil -insert CFBundleVersion -string "$$build" "$$tmp"; \
		plutil -insert CFBundlePackageType -string FMWK "$$tmp"; \
		plutil -insert CFBundleExecutable -string SpliceKit "$$tmp"; \
		mv "$$tmp" "$@"

DEPLOY_INPUTS = $(OUTPUT) $(LUA_LICENSE) $(FRAMEWORK_INFO) mixer-resources tools vp9-prototype mkv-prototype
deploy: $(DEPLOY_INPUTS)
	@"$(DEPLOY_PYTHON)" Scripts/deploy.py deploy $(DEPLOY_LAUNCH) \
		--framework "$(OUTPUT)" --license "$(LUA_LICENSE)" --info "$(FRAMEWORK_INFO)" \
		--mixer-resources "$(BUILD_DIR)/RolesBasedMixer" \
		--vp9 "$(VP9_DECODER_BUNDLE)" --mkv "$(MKV_IMPORT_BUNDLE)" --entitlements "$(ENTITLEMENTS)" \
		$(foreach tool,$(SWIFT_TOOLS),--tool "$(tool)")

launch: DEPLOY_LAUNCH = --launch
launch: deploy

recover-deploy:
	@"$(DEPLOY_PYTHON)" Scripts/deploy.py recover

endif
