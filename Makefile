# agent-link: build, test and install with the Command Line Tools alone (no Xcode).
BIN_DIR ?= $(HOME)/.local/bin
AGENTS_DIR ?= $(HOME)/Library/LaunchAgents
LOG ?= $(HOME)/Library/Logs/agentlinkd.log
LABEL ?= local.agent-link.agentlinkd
PLIST = $(AGENTS_DIR)/$(LABEL).plist
# LOAD=0 installs the files without loading the LaunchAgent (for checking the install into scratch folders).
LOAD ?= 1
# AGENT_LINK_HOME, when set, is written into the LaunchAgent, so a check can run a second daemon (with its own
# LABEL) on a scratch socket beside the real one.
AGENT_LINK_HOME ?=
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

# Paths are quoted everywhere, as ~/Library/Application Support holds a space; the plist's values are set with
# plutil, so no character in a path can break its XML.
install: build
	mkdir -p "$(BIN_DIR)" "$(AGENTS_DIR)" "$$(dirname "$(LOG)")"
	cp .build/release/agentlinkd .build/release/agent-link "$(BIN_DIR)/"
	cp LaunchAgent/agentlinkd.plist.in "$(PLIST)"
	plutil -replace Label -string "$(LABEL)" "$(PLIST)"
	plutil -replace ProgramArguments -array "$(PLIST)"
	plutil -insert ProgramArguments.0 -string "$(BIN_DIR)/agentlinkd" "$(PLIST)"
	plutil -replace StandardErrorPath -string "$(LOG)" "$(PLIST)"
	if [ -n "$(AGENT_LINK_HOME)" ]; then \
		plutil -replace EnvironmentVariables -dictionary "$(PLIST)"; \
		plutil -replace EnvironmentVariables.AGENT_LINK_HOME -string "$(AGENT_LINK_HOME)" "$(PLIST)"; \
	fi
	plutil -lint "$(PLIST)"
	if [ "$(LOAD)" = 1 ]; then \
		launchctl bootout "gui/$$(id -u)/$(LABEL)" 2>/dev/null || true; \
		launchctl bootstrap "gui/$$(id -u)" "$(PLIST)"; \
	fi

uninstall:
	launchctl bootout "gui/$$(id -u)/$(LABEL)" 2>/dev/null || true
	rm -f "$(PLIST)" "$(BIN_DIR)/agentlinkd" "$(BIN_DIR)/agent-link"
