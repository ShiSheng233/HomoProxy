SHELL := /bin/bash
BUILD := $(CURDIR)/.build
XCODE := xcodebuild -project HomoProxy.xcodeproj -scheme HomoProxy -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(BUILD)/DerivedData"
export CLANG_MODULE_CACHE_PATH := $(CURDIR)/.cache/clang
export SWIFT_MODULECACHE_PATH := $(CURDIR)/.cache/swift
export GOMODCACHE := $(CURDIR)/.cache/go-mod
export GOCACHE := $(CURDIR)/.cache/go-build
export GOPATH := $(CURDIR)/.cache/go
.PHONY: generate build
generate: Resources/AppIcon.icns
	xcodegen generate --spec project.yml
Resources/AppIcon.icns: Scripts/icon.swift
	mkdir -p "$(BUILD)" Resources .cache
	xcrun swift -module-cache-path "$(SWIFT_MODULECACHE_PATH)" $< "$(BUILD)/AppIcon.iconset"
	iconutil -c icns -o "$@" "$(BUILD)/AppIcon.iconset"
build: generate
	$(XCODE) -configuration Debug CODE_SIGNING_ALLOWED=NO build
.PHONY: test-model
test-model:
	mkdir -p "$(BUILD)" .cache
	xcrun swiftc -module-cache-path "$(SWIFT_MODULECACHE_PATH)" Shared/Settings.swift Shared/ServiceModels.swift Tests/ModelChecks.swift -o "$(BUILD)/ModelChecks"
	"$(BUILD)/ModelChecks"
.PHONY: test-tunnel test-go test-race vet
test-tunnel:
	mkdir -p "$(BUILD)" .cache
	xcrun swiftc -swift-version 5 -module-cache-path "$(SWIFT_MODULECACHE_PATH)" SystemExtension/TunnelLayout.swift SystemExtension/PacketBatch.swift Tests/TunnelChecks.swift -o "$(BUILD)/TunnelChecks"
	"$(BUILD)/TunnelChecks"
test-go:
	Scripts/build-go.sh test
test-race:
	Scripts/build-go.sh race
vet:
	Scripts/build-go.sh vet
