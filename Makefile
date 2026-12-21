# agent-link: build, test and install with the Command Line Tools alone (no Xcode).
BIN_DIR ?= $(HOME)/.local/bin
AGENTS_DIR ?= $(HOME)/Library/LaunchAgents
LOG ?= $(HOME)/Library/Logs/agentlinkd.log
LABEL := local.agent-link.agentlinkd
PLIST := $(AGENTS_DIR)/$(LABEL).plist
# LOAD=0 installs the files without loading the LaunchAgent (for checking the install into scratch folders).
LOAD ?= 1
# Swift Testing under the Command Line Tools needs its framework and library paths spelled out.
F := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
L := /Library/Developer/CommandLineTools/Library/Developer/usr/lib
TESTING_FLAGS := -Xswiftc -F$(F) -Xlinker -F$(F) -Xlinker -rpath -Xlinker $(F) -Xlinker -rpath -Xlinker $(L)

.PHONY: build test install uninstall

# Products are built one at a time: a whole-package build also compiles swift-argument-parser's manual
# plugin, which fails to link against the Command Line Tools' PackagePlugin.
build:
	swift build -c release --product agentlinkd
	swift build -c release --product agent-link

# The test bundle is built as its own product for the same reason, then run without a second build.
test:
	swift build --product AgentLinkPackageTests $(TESTING_FLAGS)
	swift test --skip-build $(TESTING_FLAGS)

install: build
	mkdir -p $(BIN_DIR) $(AGENTS_DIR) $(dir $(LOG))
	cp .build/release/agentlinkd .build/release/agent-link $(BIN_DIR)/
	sed -e 's#@BIN_DIR@#$(BIN_DIR)#' -e 's#@LOG@#$(LOG)#' LaunchAgent/agentlinkd.plist.in > $(PLIST)
	plutil -lint $(PLIST)
	if [ "$(LOAD)" = 1 ]; then \
		launchctl bootout gui/$$(id -u)/$(LABEL) 2>/dev/null || true; \
		launchctl bootstrap gui/$$(id -u) $(PLIST); \
	fi

uninstall:
	launchctl bootout gui/$$(id -u)/$(LABEL) 2>/dev/null || true
	rm -f $(PLIST) $(BIN_DIR)/agentlinkd $(BIN_DIR)/agent-link
