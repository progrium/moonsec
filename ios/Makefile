# Telecons.app for iPhone and iPad, and for Apple TV, without an Xcode project: zig builds
# libtelecons and the iroh shim for the platform, swiftc compiles the shared Swift file
# and the platform's own against them, and the bundle is put together and signed here.
# Needs macOS with Xcode installed (for the SDKs, simctl and devicectl), Zig, and the Rust
# iOS and tvOS targets (see README.md).
#
#   make                  iOS simulator build: build/iOS-simulator/Telecons.app
#   make sim              build, boot an iPad simulator, install and launch
#   make device PROFILE=path/to/Telecons.mobileprovision
#                         device build, install and launch on a connected iPhone or iPad
#   make tv               tvOS simulator build: build/tvOS-simulator/Telecons.app
#   make tvsim            build, boot an Apple TV simulator, install and launch
#   make tvdevice PROFILE=path/to/TeleconsTV.mobileprovision
#                         device build, install and launch on a paired Apple TV
#   make device PROFILE=... EXT_PROFILE=path/to/TeleconsBroadcast.mobileprovision
#                         the same with the screen broadcast extension, so the iPhone or
#                         iPad can share its screen (both profiles need the App Group)
#   make udid / tvudid    the UDIDs of the paired iPhones and iPads (Apple TVs), to
#                         register on developer.apple.com for the profile
#   make clean
#
# The tv targets are the others with OS=tvos (make OS=tvos sim is make tvsim).
# Variables: OS=ios|tvos, PLATFORM=simulator|device, MIN_OS (16.0 for iOS, 17.0 for
# tvOS), BUNDLE_ID, SIGN_ID (ad hoc "-" for the simulator), DEVICE (name, id or UDID from
# `xcrun devicectl list devices`), SDK_PATH (an SDK other than the one xcrun picks).
# iOS only: EXT_BUNDLE_ID (set: build TeleconsBroadcast.appex into the app; the simulator
# build sets it), APP_GROUP (shared by the app and the extension; `device` reads it from
# the profiles), EXT_PROFILE and EXT_ENTITLEMENTS (`device` fills these in).

ROOT      := ..
SWIFTC    ?= swiftc
ZIG       ?= zig
BUNDLE_ID ?= xyz.progrium.telecons
OS        ?= ios
PLATFORM  ?= simulator
SIGN_ID   ?= -
PROFILE   ?=
ENTITLEMENTS ?=
SDK_PATH  ?=

ifeq ($(OS),tvos)
  MIN_OS    ?= 17.0
  SOURCES   := TeleconsShared.swift TeleconsTV.swift
  PLIST     := Info-tvOS.plist
  OS_NAME   := tvOS
  ifeq ($(PLATFORM),device)
    SDK          := appletvos
    ZIG_TARGET   := aarch64-tvos.$(MIN_OS)
    SWIFT_TARGET := arm64-apple-tvos$(MIN_OS)
    PLIST_PLAT   := AppleTVOS
  else
    SDK          := appletvsimulator
    ZIG_TARGET   := aarch64-tvos.$(MIN_OS)-simulator
    SWIFT_TARGET := arm64-apple-tvos$(MIN_OS)-simulator
    PLIST_PLAT   := AppleTVSimulator
  endif
else ifeq ($(OS),ios)
  MIN_OS    ?= 16.0
  SOURCES   := TeleconsShared.swift TeleconsClient.swift TeleconsShareCommon.swift TeleconsShare.swift
  PLIST     := Info.plist
  OS_NAME   := iOS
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
else
  $(error OS must be ios or tvos)
endif

PREFIX := $(abspath $(ROOT))/zig-out-$(OS)-$(PLATFORM)
LIBS   := $(PREFIX)/lib/libtelecons.a $(PREFIX)/lib/libopus.a $(PREFIX)/lib/libiroh_shim.a
APP    := build/$(OS_NAME)-$(PLATFORM)/Telecons.app

# What the Swift files and the archives use. The shim's part is what its undefined
# symbols need: Security, CoreFoundation, SystemConfiguration, Network (netwatch's path
# monitor), the Objective-C runtime and iconv. tvOS has all of them.
FRAMEWORKS := UIKit AVFoundation VideoToolbox CoreMedia CoreVideo GameController \
              Security CoreFoundation SystemConfiguration Network

# ---- iOS: the screen broadcast extension (sharing this device's screen) ------------
# TeleconsBroadcast.appex in the app's PlugIns: the library again (the extension is its own
# process, and the host runs there), ReplayKit, and NSExtensionMain as the entry point.
# The app and the extension share the host's key through APP_GROUP. In the simulator the
# group comes from an ad hoc signature's entitlements; on a device, from the profiles.
EXT_BUNDLE_ID    ?=
APP_GROUP        ?=
EXT_PROFILE      ?=
EXT_ENTITLEMENTS ?=
EXT_SOURCES      := TeleconsShareCommon.swift TeleconsBroadcast.swift
ifeq ($(OS),ios)
  FRAMEWORKS += ReplayKit CoreImage
  ifeq ($(PLATFORM),simulator)
    EXT_BUNDLE_ID := $(BUNDLE_ID).broadcast
    APP_GROUP     := group.$(BUNDLE_ID)
  endif
endif
LINK := $(LIBS) $(foreach f,$(FRAMEWORKS),-framework $(f)) -lobjc -liconv -lresolv
EXT      := $(APP)/PlugIns/TeleconsBroadcast.appex
SIM_ENTS := build/simulator.entitlements

all: $(APP)

# libtelecons.a and libiroh_shim.a for this platform. zig runs cargo for the shim and
# finds the SDK with xcrun. Always re-run: zig and cargo track their own inputs.
libs:
	cd $(ROOT) && $(ZIG) build abi-static -Dtarget=$(ZIG_TARGET) -Doptimize=fast \
		$(if $(SDK_PATH),-Dsdk="$(SDK_PATH)") --prefix "$(PREFIX)"

# An Info.plist from its template: $(call plist,bundle ID,template,output).
define plist
	sed -e 's/__BUNDLE_ID__/$(1)/g' -e 's/__PLATFORM__/$(PLIST_PLAT)/' \
	    -e "s/__PLATFORM_LOWER__/$$(echo $(PLIST_PLAT) | tr A-Z a-z)/" -e 's/__MIN_OS__/$(MIN_OS)/' \
	    -e 's/__APP_GROUP__/$(APP_GROUP)/' $(2) > "$(3)"
	plutil -convert binary1 "$(3)"
	plutil -lint -s "$(3)"
endef

# The extension (built and signed before the app that contains it).
define build_ext
	mkdir -p "$(EXT)"
	xcrun --sdk $(SDK) $(SWIFTC) -parse-as-library -application-extension -O -target $(SWIFT_TARGET) \
		-module-name TeleconsBroadcast -import-objc-header $(ROOT)/include/telecons.h \
		-o "$(EXT)/TeleconsBroadcast" $(EXT_SOURCES) $(LINK) -Xlinker -e -Xlinker _NSExtensionMain
	$(call plist,$(EXT_BUNDLE_ID),Info-Broadcast.plist,$(EXT)/Info.plist)
	$(if $(EXT_PROFILE),cp "$(EXT_PROFILE)" "$(EXT)/embedded.mobileprovision")
	codesign --force --sign "$(SIGN_ID)" --timestamp=none \
		$(if $(EXT_ENTS),--entitlements "$(EXT_ENTS)") "$(EXT)"
endef

# Simulator: the App Group comes from the ad hoc signature's entitlements, the app's and
# the extension's alike (Simulator.entitlements with the group filled in).
SIM_EXT  := $(and $(EXT_BUNDLE_ID),$(filter simulator,$(PLATFORM)))
APP_ENTS := $(or $(ENTITLEMENTS),$(if $(SIM_EXT),$(SIM_ENTS)))
EXT_ENTS := $(or $(EXT_ENTITLEMENTS),$(if $(SIM_EXT),$(SIM_ENTS)))

$(APP): libs $(SOURCES) $(PLIST) $(ENTITLEMENTS) $(if $(EXT_BUNDLE_ID),$(EXT_SOURCES) Info-Broadcast.plist)
	@rm -rf "$(APP)" && mkdir -p "$(APP)"
	xcrun --sdk $(SDK) $(SWIFTC) -parse-as-library -O -target $(SWIFT_TARGET) \
		-import-objc-header $(ROOT)/include/telecons.h \
		-o "$(APP)/Telecons" $(SOURCES) $(LINK)
	$(call plist,$(BUNDLE_ID),$(PLIST),$(APP)/Info.plist)
	printf 'APPL????' > "$(APP)/PkgInfo"
	$(if $(PROFILE),cp "$(PROFILE)" "$(APP)/embedded.mobileprovision")
	$(if $(SIM_EXT),mkdir -p build && sed -e 's/__APP_GROUP__/$(APP_GROUP)/' Simulator.entitlements > $(SIM_ENTS))
	$(if $(EXT_BUNDLE_ID),$(build_ext))
	codesign --force --sign "$(SIGN_ID)" --timestamp=none \
		$(if $(APP_ENTS),--entitlements "$(APP_ENTS)") "$(APP)"
	@echo "built $(APP)$(if $(EXT_BUNDLE_ID), with the screen broadcast extension $(EXT_BUNDLE_ID) (group $(APP_GROUP)))"

# ---- Simulator: create (once, by name), boot, install, launch ---------------------
# The newest available iOS (tvOS) runtime and the newest iPad, an iPad Pro if there is
# one (the newest Apple TV, a 4K if there is one), that runtime supports, from
# `simctl list -j runtimes`. Set SIM_TYPE (a name or id from `xcrun simctl list
# devicetypes`) or SIM_RUNTIME (an id) to pick another.
ifeq ($(OS),tvos)
  SIM_NAME   ?= Telecons Apple TV
  SIM_OS     := tvOS
  SIM_FAMILY := Apple TV
  SIM_PREFER := 4K
else
  SIM_NAME   ?= Telecons iPad
  SIM_OS     := iOS
  SIM_FAMILY := iPad
  SIM_PREFER := iPad Pro
endif
SIM_TYPE    ?=
SIM_RUNTIME ?=
UUID_RE     := [0-9A-F]{8}-([0-9A-F]{4}-){3}[0-9A-F]{12}
SIM_PICK    := import json,sys; \
  rs=[r for r in json.load(sys.stdin)["runtimes"] if r["name"].startswith("$(SIM_OS) ") and r.get("isAvailable")]; \
  rs.sort(key=lambda r: [int(x) for x in r["version"].split(".")]); \
  r=([x for x in rs if x["identifier"]==sys.argv[1]] or rs or [None])[-1]; \
  ts=[t for t in (r or {}).get("supportedDeviceTypes",[]) if t.get("productFamily")=="$(SIM_FAMILY)"]; \
  t=([x for x in ts if "$(SIM_PREFER)" in x["name"]] or ts or [{"identifier":""}])[-1]; \
  print(r["identifier"] if r else "-", t["identifier"] or "-")

sim:
	$(MAKE) PLATFORM=simulator
	@set -e; \
	set -- $$(xcrun simctl list -j runtimes | /usr/bin/python3 -c '$(SIM_PICK)' '$(SIM_RUNTIME)'); \
	RT=$$1; TYPE='$(SIM_TYPE)'; [ -n "$$TYPE" ] || TYPE=$$2; \
	[ "$$RT" != "-" ] || { \
		echo "no available $(SIM_OS) simulator runtime; install one with: xcodebuild -downloadPlatform $(SIM_OS)"; exit 1; }; \
	[ "$$TYPE" != "-" ] || { echo "no $(SIM_FAMILY) device type for $$RT; set SIM_TYPE (see xcrun simctl list devicetypes)"; exit 1; }; \
	U=$$(xcrun simctl list devices available | grep -F "    $(SIM_NAME) (" | grep -oE '$(UUID_RE)' | head -1); \
	if [ -z "$$U" ]; then echo "creating simulator '$(SIM_NAME)' ($$TYPE, $$RT)"; U=$$(xcrun simctl create "$(SIM_NAME)" "$$TYPE" "$$RT"); fi; \
	xcrun simctl boot $$U 2>/dev/null || true; \
	open -a Simulator; \
	xcrun simctl bootstatus $$U -b >/dev/null; \
	xcrun simctl install $$U build/$(OS_NAME)-simulator/Telecons.app; \
	xcrun simctl launch --console-pty --terminate-running-process $$U $(BUNDLE_ID)

# ---- Device: sign with a development profile, install and launch -----------------
# The bundle ID and entitlements come from the profile (BUNDLE_ID only fills in a
# wildcard profile). SIGN_ID defaults to the first "Apple Development" identity.
# DEVICE (a name, CoreDevice identifier or UDID) picks the device. Without it, pick-device.py
# takes the paired iPhone or iPad (Apple TV for OS=tvos) in the profile that is reachable
# now, and stops with a list when more than one could be meant.
DEVICE   ?=
DEV_PROF := build/device.profile.plist
DEV_ENTS := build/device.entitlements
EXT_PROF := build/broadcast.profile.plist
EXT_DEV_ENTS := build/broadcast.entitlements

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
	EXTID=; GROUP=; \
	if [ -n "$(EXT_PROFILE)" ]; then \
		[ -f "$(EXT_PROFILE)" ] || { echo "EXT_PROFILE: no such file: $(EXT_PROFILE)"; exit 1; }; \
		security cms -D -i "$(EXT_PROFILE)" > $(EXT_PROF) 2>/dev/null; \
		/usr/libexec/PlistBuddy -x -c 'Print :Entitlements' $(EXT_PROF) > $(EXT_DEV_ENTS); \
		EXTAPP=$$(/usr/libexec/PlistBuddy -c 'Print :application-identifier' $(EXT_DEV_ENTS)); \
		EXTID=$${EXTAPP#*.}; \
		case "$$EXTID" in *'*') EXTID="$$ID.broadcast"; \
			/usr/libexec/PlistBuddy -c "Set :application-identifier $${EXTAPP%%.*}.$$EXTID" $(EXT_DEV_ENTS);; esac; \
		case "$$EXTID" in "$$ID".*) ;; *) \
			echo "the extension's bundle ID ($$EXTID) must start with the app's ($$ID.); see README.md"; exit 1;; esac; \
		GROUP=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' $(DEV_ENTS) 2>/dev/null || true); \
		EXTGROUP=$$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' $(EXT_DEV_ENTS) 2>/dev/null || true); \
		[ -n "$$GROUP" ] && [ "$$GROUP" = "$$EXTGROUP" ] || { \
			echo "both profiles need the same App Group (app: '$$GROUP', extension: '$$EXTGROUP'); see README.md"; exit 1; }; \
	fi; \
	xcrun devicectl list devices --quiet --json-output build/devices.json >/dev/null; \
	DEV=$$(/usr/bin/python3 pick-device.py build/devices.json $(SIM_OS) $(DEV_PROF) '$(DEVICE)'); \
	echo "bundle ID: $$ID  device: $$DEV  identity: $$SIGN$${EXTID:+  extension: $$EXTID  group: $$GROUP}"; \
	if [ -n "$$EXTID" ]; then \
		$(MAKE) PLATFORM=device SIGN_ID="$$SIGN" PROFILE="$(PROFILE)" ENTITLEMENTS=$(DEV_ENTS) BUNDLE_ID="$$ID" \
			EXT_BUNDLE_ID="$$EXTID" APP_GROUP="$$GROUP" EXT_PROFILE="$(EXT_PROFILE)" EXT_ENTITLEMENTS=$(EXT_DEV_ENTS); \
	else \
		$(MAKE) PLATFORM=device SIGN_ID="$$SIGN" PROFILE="$(PROFILE)" ENTITLEMENTS=$(DEV_ENTS) BUNDLE_ID="$$ID"; \
	fi; \
	xcrun devicectl device install app --device "$$DEV" build/$(OS_NAME)-device/Telecons.app; \
	xcrun devicectl device process launch --terminate-existing --device "$$DEV" "$$ID"

# The UDID developer.apple.com asks for when registering a device. devicectl's own
# Identifier column is a CoreDevice id, not the UDID, so read it from the JSON.
UDID_PICK := import json,sys; \
  ds=json.load(open(sys.argv[1]))["result"]["devices"]; \
  ds=[d for d in ds if d.get("hardwareProperties",{}).get("platform","")=="$(SIM_OS)"]; \
  [print(d["hardwareProperties"].get("udid","?"), " ", d.get("deviceProperties",{}).get("name","?"), \
    "(" + d.get("connectionProperties",{}).get("pairingState","?") + ")") for d in ds]; \
  ds or print("no $(SIM_OS) device; pair one first (see README.md)")

udid:
	@mkdir -p build; xcrun devicectl list devices --quiet --json-output build/devices.json >/dev/null; \
	/usr/bin/python3 -c '$(UDID_PICK)' build/devices.json

# ---- Apple TV: the same with OS=tvos -----------------------------------------------
tv:
	$(MAKE) OS=tvos
tvsim:
	$(MAKE) OS=tvos sim
tvdevice:
	$(MAKE) OS=tvos device
tvudid:
	@$(MAKE) --no-print-directory OS=tvos udid

clean:
	rm -rf build

.PHONY: all libs sim device udid tv tvsim tvdevice tvudid clean
