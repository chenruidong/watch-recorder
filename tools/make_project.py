#!/usr/bin/env python3
"""Generate WatchRecorder.xcodeproj (iOS Companion + embedded Apple Watch app +
standalone watchOS scheme + macOS Local Transcriber & Review app + iOS & macOS unit tests)
using only standard Python.

Signing team and bundle ID prefix are inherited from Config.xcconfig (which optionally
includes gitignored local.xcconfig) so no personal identifiers are committed.
"""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / "WatchRecorder.xcodeproj"
PROJECT.mkdir(exist_ok=True)


def uid(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()[:24].upper()


objects: list[str] = []


def add(name: str, value: str) -> None:
    objects.append(f"{uid(name)} = {{ {value} }};")


shared_files = sorted((ROOT / "Shared").rglob("*.swift"))
ios_files = sorted((ROOT / "App").rglob("*.swift"))
watch_files = sorted((ROOT / "WatchApp").rglob("*.swift"))
mac_files = sorted((ROOT / "MacApp").rglob("*.swift"))
all_test_files = sorted((ROOT / "Tests").rglob("*.swift"))

# Mac-only integration tests live in *MacTests.swift; shared core tests run on both iOS & macOS.
ios_test_files = [f for f in all_test_files if not f.name.endswith("MacTests.swift")]
mac_test_files = all_test_files

for f in shared_files:
    rel = str(f.relative_to(ROOT))
    add(rel, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = "<group>";')
    add(rel + ":ios-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")
    add(rel + ":watch-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")
    add(rel + ":mac-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")

for f in ios_files:
    rel = str(f.relative_to(ROOT))
    add(rel, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = "<group>";')
    add(rel + ":ios-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")

for f in watch_files:
    rel = str(f.relative_to(ROOT))
    add(rel, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = "<group>";')
    add(rel + ":watch-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")

for f in mac_files:
    rel = str(f.relative_to(ROOT))
    add(rel, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = "<group>";')
    add(rel + ":mac-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")

for f in all_test_files:
    rel = str(f.relative_to(ROOT))
    add(rel, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = "{rel}"; sourceTree = "<group>";')
    if f in ios_test_files:
        add(rel + ":ios-test-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")
    if f in mac_test_files:
        add(rel + ":mac-test-build", f"isa = PBXBuildFile; fileRef = {uid(rel)};")

add("config-xcconfig", 'isa = PBXFileReference; lastKnownFileType = text.xcconfig; name = Config.xcconfig; path = "Config.xcconfig"; sourceTree = "<group>";')
add("ios-assets", 'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = "App/Assets.xcassets"; sourceTree = "<group>";')
add("ios-assets-build", f'isa = PBXBuildFile; fileRef = {uid("ios-assets")};')
add("mac-assets-build", f'isa = PBXBuildFile; fileRef = {uid("ios-assets")};')
add("watch-assets", 'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = "WatchApp/Assets.xcassets"; sourceTree = "<group>";')
add("watch-assets-build", f'isa = PBXBuildFile; fileRef = {uid("watch-assets")};')

add("ios-info-plist", 'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "App/Info.plist"; sourceTree = "<group>";')
add("watch-info-plist", 'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "WatchApp/Info.plist"; sourceTree = "<group>";')
add("mac-info-plist", 'isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = "MacApp/Info.plist"; sourceTree = "<group>";')
add("mac-entitlements", 'isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = "MacApp/WatchRecorderMac.entitlements"; sourceTree = "<group>";')

tinyasr_xcfw = ROOT / "Vendor" / "tinyasr" / "TinyASR.xcframework"
tinyasr_models = ROOT / "Vendor" / "tinyasr" / "Models"
has_tinyasr = tinyasr_xcfw.exists()
has_tinyasr_models = tinyasr_models.exists()

if has_tinyasr:
    add("tinyasr-xcframework", 'isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; name = TinyASR.xcframework; path = "Vendor/tinyasr/TinyASR.xcframework"; sourceTree = "<group>";')
    add("tinyasr-xcframework-build", f'isa = PBXBuildFile; fileRef = {uid("tinyasr-xcframework")};')
if has_tinyasr_models:
    add("tinyasr-models-folder", 'isa = PBXFileReference; lastKnownFileType = folder; name = TinyASRModels; path = "Vendor/tinyasr/Models"; sourceTree = "<group>";')
    add("tinyasr-models-build", f'isa = PBXBuildFile; fileRef = {uid("tinyasr-models-folder")};')

add("product-ios-app", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = "WatchRecorder.app"; sourceTree = BUILT_PRODUCTS_DIR;')
add("product-watch-app", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = "WatchRecorderWatch.app"; sourceTree = BUILT_PRODUCTS_DIR;')
add("product-ios-tests", 'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = "WatchRecorderTests.xctest"; sourceTree = BUILT_PRODUCTS_DIR;')
add("product-mac-app", 'isa = PBXFileReference; explicitFileType = wrapper.application; path = "WatchRecorder.app"; sourceTree = BUILT_PRODUCTS_DIR;')
add("product-mac-tests", 'isa = PBXFileReference; explicitFileType = wrapper.cfbundle; path = "WatchRecorderMacTests.xctest"; sourceTree = BUILT_PRODUCTS_DIR;')

add("embed-watch-build", f'isa = PBXBuildFile; fileRef = {uid("product-watch-app")}; settings = {{ ATTRIBUTES = (RemoveHeadersOnCopy, ); }};')

add("group-shared", "isa = PBXGroup; children = (" + ",".join(uid(str(f.relative_to(ROOT))) for f in shared_files) + '); name = Shared; sourceTree = "<group>";')
add("group-ios", "isa = PBXGroup; children = (" + ",".join(uid(str(f.relative_to(ROOT))) for f in ios_files) + f',{uid("ios-assets")},{uid("ios-info-plist")}); name = App; sourceTree = "<group>";')
add("group-watch", "isa = PBXGroup; children = (" + ",".join(uid(str(f.relative_to(ROOT))) for f in watch_files) + f',{uid("watch-assets")},{uid("watch-info-plist")}); name = WatchApp; sourceTree = "<group>";')
add("group-mac", "isa = PBXGroup; children = (" + ",".join(uid(str(f.relative_to(ROOT))) for f in mac_files) + f',{uid("mac-info-plist")},{uid("mac-entitlements")}); name = MacApp; sourceTree = "<group>";')
add("group-tests", "isa = PBXGroup; children = (" + ",".join(uid(str(f.relative_to(ROOT))) for f in all_test_files) + '); name = Tests; sourceTree = "<group>";')
add("group-products", f'isa = PBXGroup; children = ({uid("product-ios-app")},{uid("product-watch-app")},{uid("product-ios-tests")},{uid("product-mac-app")},{uid("product-mac-tests")}); name = Products; sourceTree = "<group>";')
vendor_children = []
if has_tinyasr:
    vendor_children.append(uid("tinyasr-xcframework"))
if has_tinyasr_models:
    vendor_children.append(uid("tinyasr-models-folder"))
add("group-vendor", f'isa = PBXGroup; children = ({",".join(vendor_children)}); name = Vendor; sourceTree = "<group>";')
add("group-main", f'isa = PBXGroup; children = ({uid("config-xcconfig")},{uid("group-shared")},{uid("group-ios")},{uid("group-watch")},{uid("group-mac")},{uid("group-tests")},{uid("group-vendor")},{uid("group-products")}); name = WatchRecorder; sourceTree = "<group>";')

# Build phases
add(
    "phase-ios-sources",
    "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("
    + ",".join(uid(str(f.relative_to(ROOT)) + ":ios-build") for f in shared_files + ios_files)
    + "); runOnlyForDeploymentPostprocessing = 0;",
)
ios_fw_files = [uid("tinyasr-xcframework-build")] if has_tinyasr else []
add("phase-ios-frameworks", f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({",".join(ios_fw_files)}); runOnlyForDeploymentPostprocessing = 0;')
ios_res_files = [uid("ios-assets-build")] + ([uid("tinyasr-models-build")] if has_tinyasr_models else [])
add("phase-ios-resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(ios_res_files)}); runOnlyForDeploymentPostprocessing = 0;')
add(
    "phase-ios-embed-watch",
    f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = "$(CONTENTS_FOLDER_PATH)/Watch"; dstSubfolderSpec = 16; '
    f'files = ({uid("embed-watch-build")}); name = "Embed Watch Content"; runOnlyForDeploymentPostprocessing = 0;',
)

add(
    "phase-watch-sources",
    "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("
    + ",".join(uid(str(f.relative_to(ROOT)) + ":watch-build") for f in shared_files + watch_files)
    + "); runOnlyForDeploymentPostprocessing = 0;",
)
add("phase-watch-frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
add("phase-watch-resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({uid("watch-assets-build")}); runOnlyForDeploymentPostprocessing = 0;')

add(
    "phase-mac-sources",
    "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("
    + ",".join(uid(str(f.relative_to(ROOT)) + ":mac-build") for f in shared_files + mac_files)
    + "); runOnlyForDeploymentPostprocessing = 0;",
)
add("phase-mac-frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")
add("phase-mac-resources", f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({uid("mac-assets-build")}); runOnlyForDeploymentPostprocessing = 0;')

add(
    "phase-ios-test-sources",
    "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("
    + ",".join(uid(str(f.relative_to(ROOT)) + ":ios-test-build") for f in ios_test_files)
    + "); runOnlyForDeploymentPostprocessing = 0;",
)
add("phase-ios-test-frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")

add(
    "phase-mac-test-sources",
    "isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ("
    + ",".join(uid(str(f.relative_to(ROOT)) + ":mac-test-build") for f in mac_test_files)
    + "); runOnlyForDeploymentPostprocessing = 0;",
)
add("phase-mac-test-frameworks", "isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;")

# Target dependencies
add("watch-proxy", f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target-watch")}; remoteInfo = WatchRecorderWatch;')
add("watch-dep", f'isa = PBXTargetDependency; target = {uid("target-watch")}; targetProxy = {uid("watch-proxy")};')

add("ios-test-proxy", f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target-ios")}; remoteInfo = WatchRecorder;')
add("ios-test-dep", f'isa = PBXTargetDependency; target = {uid("target-ios")}; targetProxy = {uid("ios-test-proxy")};')

add("mac-test-proxy", f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("target-mac")}; remoteInfo = WatchRecorderMac;')
add("mac-test-dep", f'isa = PBXTargetDependency; target = {uid("target-mac")}; targetProxy = {uid("mac-test-proxy")};')

# Build configurations
for scope in ["project", "ios", "watch", "ios-tests", "mac", "mac-tests"]:
    for config in ["Debug", "Release"]:
        if scope in ("mac", "mac-tests"):
            common = (
                "ALWAYS_SEARCH_USER_PATHS = NO; "
                "MACOSX_DEPLOYMENT_TARGET = 14.0; "
                "SDKROOT = macosx; "
                "SWIFT_VERSION = 5.0; "
                'SUPPORTED_PLATFORMS = "macosx"; '
                "ENABLE_TESTABILITY = YES; "
            )
        elif scope == "watch":
            common = (
                "ALWAYS_SEARCH_USER_PATHS = NO; "
                "WATCHOS_DEPLOYMENT_TARGET = 11.0; "
                "SDKROOT = watchos; "
                "SWIFT_VERSION = 5.0; "
                'SUPPORTED_PLATFORMS = "watchos watchsimulator"; '
                'TARGETED_DEVICE_FAMILY = "4"; '
                "ENABLE_TESTABILITY = YES; "
            )
        elif scope == "project":
            common = (
                "ALWAYS_SEARCH_USER_PATHS = NO; "
                "SWIFT_VERSION = 5.0; "
                "ENABLE_TESTABILITY = YES; "
            )
        else:
            common = (
                "ALWAYS_SEARCH_USER_PATHS = NO; "
                "IPHONEOS_DEPLOYMENT_TARGET = 17.0; "
                "SDKROOT = iphoneos; "
                "SWIFT_VERSION = 5.0; "
                'SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"; '
                'TARGETED_DEVICE_FAMILY = "1,2"; '
                "ENABLE_TESTABILITY = YES; "
            )

        if config == "Debug":
            common += 'SWIFT_OPTIMIZATION_LEVEL = "-Onone"; SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG; '

        if scope == "ios":
            extra_ios = 'OTHER_LDFLAGS = ("$(inherited)", "-lz"); ' if has_tinyasr else ""
            if has_tinyasr:
                extra_ios += 'SWIFT_ACTIVE_COMPILATION_CONDITIONS = "$(inherited) TINYASR_AVAILABLE"; '
            common += (
                "PRODUCT_NAME = WatchRecorder; "
                "PRODUCT_MODULE_NAME = WatchRecorder; "
                'PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).WatchRecorder"; '
                "GENERATE_INFOPLIST_FILE = YES; "
                "INFOPLIST_FILE = App/Info.plist; "
                'INFOPLIST_KEY_CFBundleDisplayName = "WatchRecorder"; '
                "ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; "
                "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor; "
                "CURRENT_PROJECT_VERSION = 1; "
                "MARKETING_VERSION = 1.0.0; "
                "CODE_SIGN_STYLE = Automatic; "
                + extra_ios
            )
        elif scope == "watch":
            common += (
                "PRODUCT_NAME = WatchRecorderWatch; "
                "PRODUCT_MODULE_NAME = WatchRecorderWatch; "
                'PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).WatchRecorder.watchkitapp"; '
                "GENERATE_INFOPLIST_FILE = YES; "
                "INFOPLIST_FILE = WatchApp/Info.plist; "
                'INFOPLIST_KEY_CFBundleDisplayName = "WatchRecorder"; '
                "ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; "
                "SKIP_INSTALL = YES; "
                "CURRENT_PROJECT_VERSION = 1; "
                "MARKETING_VERSION = 1.0.0; "
                "CODE_SIGN_STYLE = Automatic; "
            )
        elif scope == "ios-tests":
            common += (
                "PRODUCT_NAME = WatchRecorderTests; "
                'PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).WatchRecorder.Tests"; '
                "GENERATE_INFOPLIST_FILE = YES; "
                'BUNDLE_LOADER = "$(TEST_HOST)"; '
                'TEST_HOST = "$(BUILT_PRODUCTS_DIR)/WatchRecorder.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/WatchRecorder"; '
                "CODE_SIGN_STYLE = Automatic; "
            )
        elif scope == "mac":
            common += (
                "PRODUCT_NAME = WatchRecorder; "
                "PRODUCT_MODULE_NAME = WatchRecorder; "
                'PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).WatchRecorder"; '
                "GENERATE_INFOPLIST_FILE = YES; "
                "INFOPLIST_FILE = MacApp/Info.plist; "
                "CODE_SIGN_ENTITLEMENTS = MacApp/WatchRecorderMac.entitlements; "
                'INFOPLIST_KEY_CFBundleDisplayName = "WatchRecorder"; '
                "ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; "
                "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor; "
                "COMBINE_HIDPI_IMAGES = YES; "
                "ENABLE_HARDENED_RUNTIME = YES; "
                "CURRENT_PROJECT_VERSION = 1; "
                "MARKETING_VERSION = 1.0.0; "
                "CODE_SIGN_STYLE = Automatic; "
            )
        elif scope == "mac-tests":
            common += (
                "PRODUCT_NAME = WatchRecorderMacTests; "
                'PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).WatchRecorder.MacTests"; '
                "GENERATE_INFOPLIST_FILE = YES; "
                'BUNDLE_LOADER = "$(TEST_HOST)"; '
                'TEST_HOST = "$(BUILT_PRODUCTS_DIR)/WatchRecorder.app/Contents/MacOS/WatchRecorder"; '
                "CODE_SIGN_STYLE = Automatic; "
            )

        base_cfg = f'baseConfigurationReference = {uid("config-xcconfig")}; ' if scope == "project" else ""
        add(f"{scope}:{config}", f"isa = XCBuildConfiguration; {base_cfg}buildSettings = {{ {common} }}; name = {config};")

    add(
        f"{scope}:configs",
        f'isa = XCConfigurationList; buildConfigurations = ({uid(f"{scope}:Debug")},{uid(f"{scope}:Release")}); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;',
    )

# Native targets
add(
    "target-watch",
    f'isa = PBXNativeTarget; buildConfigurationList = {uid("watch:configs")}; '
    f'buildPhases = ({uid("phase-watch-sources")},{uid("phase-watch-frameworks")},{uid("phase-watch-resources")}); '
    f'buildRules = (); dependencies = (); name = WatchRecorderWatch; productName = WatchRecorderWatch; '
    f'productReference = {uid("product-watch-app")}; productType = "com.apple.product-type.application";',
)
add(
    "target-ios",
    f'isa = PBXNativeTarget; buildConfigurationList = {uid("ios:configs")}; '
    f'buildPhases = ({uid("phase-ios-sources")},{uid("phase-ios-frameworks")},{uid("phase-ios-resources")},{uid("phase-ios-embed-watch")}); '
    f'buildRules = (); dependencies = ({uid("watch-dep")}); name = WatchRecorder; productName = WatchRecorder; '
    f'productReference = {uid("product-ios-app")}; productType = "com.apple.product-type.application";',
)
add(
    "target-ios-tests",
    f'isa = PBXNativeTarget; buildConfigurationList = {uid("ios-tests:configs")}; '
    f'buildPhases = ({uid("phase-ios-test-sources")},{uid("phase-ios-test-frameworks")}); '
    f'buildRules = (); dependencies = ({uid("ios-test-dep")}); name = WatchRecorderTests; productName = WatchRecorderTests; '
    f'productReference = {uid("product-ios-tests")}; productType = "com.apple.product-type.bundle.unit-test";',
)
add(
    "target-mac",
    f'isa = PBXNativeTarget; buildConfigurationList = {uid("mac:configs")}; '
    f'buildPhases = ({uid("phase-mac-sources")},{uid("phase-mac-frameworks")},{uid("phase-mac-resources")}); '
    f'buildRules = (); dependencies = (); name = WatchRecorderMac; productName = WatchRecorder; '
    f'productReference = {uid("product-mac-app")}; productType = "com.apple.product-type.application";',
)
add(
    "target-mac-tests",
    f'isa = PBXNativeTarget; buildConfigurationList = {uid("mac-tests:configs")}; '
    f'buildPhases = ({uid("phase-mac-test-sources")},{uid("phase-mac-test-frameworks")}); '
    f'buildRules = (); dependencies = ({uid("mac-test-dep")}); name = WatchRecorderMacTests; productName = WatchRecorderMacTests; '
    f'productReference = {uid("product-mac-tests")}; productType = "com.apple.product-type.bundle.unit-test";',
)

add(
    "project",
    f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 1600; TargetAttributes = {{ '
    f'{uid("target-ios-tests")} = {{ TestTargetID = {uid("target-ios")}; }}; '
    f'{uid("target-mac-tests")} = {{ TestTargetID = {uid("target-mac")}; }}; }}; }}; '
    f'buildConfigurationList = {uid("project:configs")}; compatibilityVersion = "Xcode 14.0"; '
    f'developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en,Base); '
    f'mainGroup = {uid("group-main")}; productRefGroup = {uid("group-products")}; '
    f'projectDirPath = ""; projectRoot = ""; targets = ({uid("target-ios")},{uid("target-watch")},{uid("target-ios-tests")},{uid("target-mac")},{uid("target-mac-tests")});',
)

pbxproj = (
    "// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tclasses = {};\n\tobjectVersion = 56;\n\tobjects = {\n"
    + "\n".join(objects)
    + f'\n\t}};\n\trootObject = {uid("project")};\n}}\n'
)
(PROJECT / "project.pbxproj").write_text(pbxproj)

schemes = PROJECT / "xcshareddata" / "xcschemes"
schemes.mkdir(parents=True, exist_ok=True)


def buildable(target_key: str, buildable_name: str, blueprint_name: str) -> str:
    return (
        f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid(target_key)}" '
        f'BuildableName="{buildable_name}" BlueprintName="{blueprint_name}" ReferencedContainer="container:WatchRecorder.xcodeproj"/>'
    )


ios_ref = buildable("target-ios", "WatchRecorder.app", "WatchRecorder")
watch_ref = buildable("target-watch", "WatchRecorderWatch.app", "WatchRecorderWatch")
ios_test_ref = buildable("target-ios-tests", "WatchRecorderTests.xctest", "WatchRecorderTests")
mac_ref = buildable("target-mac", "WatchRecorder.app", "WatchRecorderMac")
mac_test_ref = buildable("target-mac-tests", "WatchRecorderMacTests.xctest", "WatchRecorderMacTests")

(schemes / "WatchRecorder.xcscheme").write_text(
    f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {watch_ref}
         </BuildActionEntry>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {ios_ref}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO" parallelizable="NO">
            {ios_test_ref}
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {ios_ref}
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {ios_ref}
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""
)

(schemes / "WatchRecorderWatch.xcscheme").write_text(
    f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {watch_ref}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables/>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {watch_ref}
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {watch_ref}
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""
)

(schemes / "WatchRecorderMac.xcscheme").write_text(
    f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.7">
   <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">
            {mac_ref}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES">
      <Testables>
         <TestableReference skipped="NO" parallelizable="NO">
            {mac_test_ref}
         </TestableReference>
      </Testables>
   </TestAction>
   <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {mac_ref}
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES">
      <BuildableProductRunnable runnableDebuggingMode="0">
         {mac_ref}
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction buildConfiguration="Debug"/>
   <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
"""
)

print(
    f"Generated {PROJECT} ({len(shared_files)} shared, {len(ios_files)} iOS, "
    f"{len(watch_files)} watchOS, {len(mac_files)} macOS, {len(all_test_files)} test files)"
)
