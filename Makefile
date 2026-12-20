.DEFAULT_GOAL := build
SHELL := /bin/bash
BUILD := $(CURDIR)/.build
XCODE := xcodebuild -project HomoProxy.xcodeproj -scheme HomoProxy -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(BUILD)/DerivedData"
SWIFT_RESOLVED := HomoProxy.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
CHECKS := $(BUILD)/DerivedData/Build/Products/Debug/ViewModelChecks
GALLERY := $(BUILD)/DerivedData/Build/Products/Debug/RenderGallery
export CLANG_MODULE_CACHE_PATH := $(CURDIR)/.cache/clang
export SWIFT_MODULECACHE_PATH := $(CURDIR)/.cache/swift
export GOMODCACHE := $(CURDIR)/.cache/go-mod
export GOCACHE := $(CURDIR)/.cache/go-build
export GOPATH := $(CURDIR)/.cache/go
.PHONY: generate build
generate: Resources/AppIcon.icns
	xcodegen generate --spec project.yml
	mkdir -p "$(SWIFT_RESOLVED)"
	cp Configs/Package.resolved "$(SWIFT_RESOLVED)/Package.resolved"
Resources/AppIcon.icns: Scripts/icon.swift
	mkdir -p "$(BUILD)" Resources .cache
	xcrun swift -module-cache-path "$(SWIFT_MODULECACHE_PATH)" $< "$(BUILD)/AppIcon.iconset"
	iconutil -c icns -o "$@" "$(BUILD)/AppIcon.iconset"
build: generate
	$(XCODE) -configuration Debug -onlyUsePackageVersionsFromResolvedFile -jobs 5 CODE_SIGNING_ALLOWED=NO build
	python3 -IB Scripts/check-bundle.py "$(BUILD)/DerivedData/Build/Products/Debug/HomoProxy.app"
.PHONY: test-model
test-model:
	mkdir -p "$(BUILD)" .cache
	xcrun swiftc -module-cache-path "$(SWIFT_MODULECACHE_PATH)" Shared/Settings.swift Shared/ProfileSource.swift Shared/ProfileReview.swift Shared/ServiceModels.swift Tests/ModelChecks.swift -o "$(BUILD)/ModelChecks"
	"$(BUILD)/ModelChecks"
.PHONY: test-tunnel test-go test-race vet
test-tunnel:
	mkdir -p "$(BUILD)" .cache
	xcrun swiftc -swift-version 5 -module-cache-path "$(SWIFT_MODULECACHE_PATH)" SystemExtension/TunnelLayout.swift SystemExtension/PacketBatch.swift SystemExtension/PacketChannel.swift Tests/TunnelChecks.swift -o "$(BUILD)/TunnelChecks"
	"$(BUILD)/TunnelChecks"
test-go:
	Scripts/build-go.sh test
test-race:
	Scripts/build-go.sh race
vet:
	Scripts/build-go.sh vet

.PHONY: test test-app test-dist test-contract check release-check
test-app: generate
	xcodebuild -project HomoProxy.xcodeproj -scheme ViewModelChecks -configuration Debug -onlyUsePackageVersionsFromResolvedFile -jobs 5 -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(BUILD)/DerivedData" CODE_SIGNING_ALLOWED=NO build
	"$(CHECKS)"
test-contract: test-app
	python3 -IB Scripts/contract.py
test-dist:
	python3 -IB Distribution/test_release.py -v
test: test-model test-tunnel test-contract test-go test-dist
check: test test-race vet build
release-check: generate
	$(XCODE) -configuration Release -onlyUsePackageVersionsFromResolvedFile -jobs 5 CODE_SIGNING_ALLOWED=NO build
	python3 -IB Scripts/check-bundle.py "$(BUILD)/DerivedData/Build/Products/Release/HomoProxy.app"

# These opt-in targets use the offline renderer. It has no application
# delegate, tunnel manager, or daemon entry point.
.PHONY: preview-check gallery-tool gallery motion
preview-check: build
	python3 -IB Scripts/check-previews.py
gallery-tool: generate
	xcodebuild -project HomoProxy.xcodeproj -scheme RenderGallery -configuration Debug -onlyUsePackageVersionsFromResolvedFile -jobs 5 -destination 'platform=macOS,arch=arm64' -derivedDataPath "$(BUILD)/DerivedData" CODE_SIGNING_ALLOWED=NO build
gallery: gallery-tool
	"$(GALLERY)" "$(BUILD)/Gallery"
motion: gallery-tool
	"$(GALLERY)" "$(BUILD)/Motion/frames" --motion
	bash Scripts/render-motion.sh "$(BUILD)/Motion/frames" "$(BUILD)/Motion"
