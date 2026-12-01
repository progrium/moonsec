# Telecons.app for iPhone and iPad, without an Xcode project: zig builds libtelecons and
# the iroh shim for iOS, swiftc compiles TeleconsClient.swift against them, and the
# bundle is put together and signed here. Needs macOS with Xcode installed (for the SDKs,
# simctl and devicectl), Zig, and the Rust iOS targets (see README.md).
#
#   make                  simulator build: build/iOS-simulator/Telecons.app
#   make sim              build, boot a simulator, install and launch
#   make device PROFILE=path/to/Telecons.mobileprovision
#                         device build, install and launch on a connected iPhone or iPad
#   make clean
#
# Variables: PLATFORM=simulator|device, MIN_OS (16.0), BUNDLE_ID, SIGN_ID (ad hoc "-"
# for the simulator), DEVICE (name or id from `xcrun devicectl list devices`),
# SDK_PATH (an SDK other than the one xcrun picks).

ROOT      := ..
SWIFTC    ?= swiftc
ZIG       ?= zig
BUNDLE_ID ?= xyz.progrium.telecons
MIN_OS    ?= 16.0
PLATFORM  ?= simulator
SIGN_ID   ?= -
PROFILE   ?=
ENTITLEMENTS ?=
SDK_PATH  ?=

ifeq ($(PLATFORM),device)
  SDK          := iphoneos
  ZIG_TARGET   := aarch64-ios.$(MIN_OS)
  SWIFT_TARGET := arm64-apple-ios$(MIN_OS)
  PLIST_PLAT   := iPhoneOS
else
  SDK          := iphonesimulator
  ZIG_TARGET   := aarch64-ios.$(MIN_OS)-simulator
  SWIFT_TARGET := arm64-apple-ios$(MIN_OS)-simulator
  PLIST_PLAT   := iPhoneSimulator
endif

PREFIX := $(abspath $(ROOT))/zig-out-ios-$(PLATFORM)
LIBS   := $(PREFIX)/lib/libtelecons.a $(PREFIX)/lib/libopus.a $(PREFIX)/lib/libiroh_shim.a
APP    := build/iOS-$(PLATFORM)/Telecons.app

# What the Swift file and the archives use. The shim's part is what its undefined
# symbols need: Security, CoreFoundation, SystemConfiguration, Network (netwatch's path
# monitor), the Objective-C runtime and iconv.
FRAMEWORKS := UIKit AVFoundation VideoToolbox CoreMedia CoreVideo GameController \
              Security CoreFoundation SystemConfiguration Network
LINK := $(LIBS) $(foreach f,$(FRAMEWORKS),-framework $(f)) -lobjc -liconv -lresolv

all: $(APP)

# libtelecons.a and libiroh_shim.a for this platform. zig runs cargo for the shim and
# finds the SDK with xcrun. Always re-run: zig and cargo track their own inputs.
libs:
	cd $(ROOT) && $(ZIG) build abi-static -Dtarget=$(ZIG_TARGET) -Doptimize=fast \
		$(if $(SDK_PATH),-Dsdk="$(SDK_PATH)") --prefix "$(PREFIX)"

$(APP): libs TeleconsClient.swift Info.plist $(ENTITLEMENTS)
	@rm -rf "$(APP)" && mkdir -p "$(APP)"
	xcrun --sdk $(SDK) $(SWIFTC) -parse-as-library -O -target $(SWIFT_TARGET) \
		-import-objc-header $(ROOT)/include/telecons.h \
		-o "$(APP)/Telecons" TeleconsClient.swift $(LINK)
	sed -e 's/__BUNDLE_ID__/$(BUNDLE_ID)/g' -e 's/__PLATFORM__/$(PLIST_PLAT)/' \
	    -e "s/__PLATFORM_LOWER__/$$(echo $(PLIST_PLAT) | tr A-Z a-z)/" -e 's/__MIN_OS__/$(MIN_OS)/' \
	    Info.plist > "$(APP)/Info.plist"
	plutil -convert binary1 "$(APP)/Info.plist"
	plutil -lint -s "$(APP)/Info.plist"
	printf 'APPL????' > "$(APP)/PkgInfo"
	$(if $(PROFILE),cp "$(PROFILE)" "$(APP)/embedded.mobileprovision")
	codesign --force --sign "$(SIGN_ID)" --timestamp=none \
		$(if $(ENTITLEMENTS),--entitlements "$(ENTITLEMENTS)") "$(APP)"
	@echo "built $(APP)"

# ---- Simulator: create (once, by name), boot, install, launch ---------------------
# The newest available iOS runtime and the newest iPad (an iPad Pro if there is one)
# that runtime supports, from `simctl list -j runtimes`. Set SIM_TYPE (a name or id
# from `xcrun simctl list devicetypes`) or SIM_RUNTIME (an id) to pick another.
SIM_NAME    ?= Telecons iPad
SIM_TYPE    ?=
SIM_RUNTIME ?=
UUID_RE     := [0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}
SIM_PICK    := import json,sys; \
  rs=[r for r in json.load(sys.stdin)["runtimes"] if r["name"].startswith("iOS ") and r.get("isAvailable")]; \
  rs.sort(key=lambda r: [int(x) for x in r["version"].split(".")]); \
  r=([x for x in rs if x["identifier"]==sys.argv[1]] or rs or [None])[-1]; \
  ts=[t for t in (r or {}).get("supportedDeviceTypes",[]) if t.get("productFamily")=="iPad"]; \
  t=([x for x in ts if "iPad Pro" in x["name"]] or ts or [{"identifier":""}])[-1]; \
  print(r["identifier"] if r else "-", t["identifier"] or "-")

sim:
	$(MAKE) PLATFORM=simulator
	@set -e; \
	set -- $$(xcrun simctl list -j runtimes | /usr/bin/python3 -c '$(SIM_PICK)' '$(SIM_RUNTIME)'); \
	RT=$$1; TYPE='$(SIM_TYPE)'; [ -n "$$TYPE" ] || TYPE=$$2; \
	[ "$$RT" != "-" ] || { \
		echo "no available iOS simulator runtime; install one with: xcodebuild -downloadPlatform iOS"; exit 1; }; \
	[ "$$TYPE" != "-" ] || { echo "no iPad device type for $$RT; set SIM_TYPE (see xcrun simctl list devicetypes)"; exit 1; }; \
	U=$$(xcrun simctl list devices available | grep -F "    $(SIM_NAME) (" | grep -oE '$(UUID_RE)' | head -1); \
	if [ -z "$$U" ]; then echo "creating simulator '$(SIM_NAME)' ($$TYPE, $$RT)"; U=$$(xcrun simctl create "$(SIM_NAME)" "$$TYPE" "$$RT"); fi; \
	xcrun simctl boot $$U 2>/dev/null || true; \
	open -a Simulator; \
	xcrun simctl bootstatus $$U -b >/dev/null; \
	xcrun simctl install $$U build/iOS-simulator/Telecons.app; \
	xcrun simctl launch --console-pty --terminate-running-process $$U $(BUNDLE_ID)

# ---- Device: sign with a development profile, install and launch -----------------
# The bundle ID and entitlements come from the profile (BUNDLE_ID only fills in a
# wildcard profile). SIGN_ID defaults to the first "Apple Development" identity.
DEVICE   ?=
DEV_PROF := build/device.profile.plist
DEV_ENTS := build/device.entitlements

device:
	@set -e; \
	[ -n "$(PROFILE)" ] && [ -f "$(PROFILE)" ] || { \
		echo "set PROFILE=path/to/Telecons.mobileprovision (see README.md)"; exit 1; }; \
	mkdir -p build; \
	security cms -D -i "$(PROFILE)" > $(DEV_PROF) 2>/dev/null; \
	/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' $(DEV_PROF) > $(DEV_ENTS); \
	APPID=$$(/usr/libexec/PlistBuddy -c 'Print :application-identifier' $(DEV_ENTS)); \
	TEAM=$${APPID%%.*}; ID=$${APPID#*.}; \
	case "$$ID" in *'*') ID='$(BUNDLE_ID)'; \
		/usr/libexec/PlistBuddy -c "Set :application-identifier $$TEAM.$$ID" $(DEV_ENTS);; esac; \
	SIGN='$(SIGN_ID)'; \
	if [ "$$SIGN" = "-" ]; then \
		SIGN=$$(security find-identity -v -p codesigning | grep -m1 'Apple Development' | awk '{print $$2}'); \
	fi; \
	[ -n "$$SIGN" ] || { echo "no Apple Development signing identity; set SIGN_ID (see README.md)"; exit 1; }; \
	DEV='$(DEVICE)'; \
	if [ -z "$$DEV" ]; then \
		DEV=$$(xcrun devicectl list devices 2>/dev/null | grep -E 'iPad|iPhone' | grep available | grep -oE '$(UUID_RE)' | head -1); \
	fi; \
	[ -n "$$DEV" ] || { echo "no available iPhone or iPad; connect and pair one, or set DEVICE"; exit 1; }; \
	echo "bundle ID: $$ID  device: $$DEV  identity: $$SIGN"; \
	$(MAKE) PLATFORM=device SIGN_ID="$$SIGN" PROFILE="$(PROFILE)" ENTITLEMENTS=$(DEV_ENTS) BUNDLE_ID="$$ID"; \
	xcrun devicectl device install app --device "$$DEV" build/iOS-device/Telecons.app; \
	xcrun devicectl device process launch --terminate-existing --device "$$DEV" "$$ID"

clean:
	rm -rf build

.PHONY: all libs sim device clean
