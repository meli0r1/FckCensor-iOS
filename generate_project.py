"""Regenerate the dependency-free Xcode project using Python's standard library."""
from pathlib import Path
import hashlib

ROOT = Path(__file__).resolve().parent
def ident(value):
    return hashlib.sha256(value.encode()).hexdigest()[:24].upper()
def quoted(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'
objects = []
def obj(key, content):
    objects.append(f'{ident(key)} = {{ {content} }};')
def refs(keys):
    return '(' + ', '.join(ident(key) for key in keys) + ',)'

sources = sorted(ROOT.glob('FckCensor/*.swift')) + sorted(ROOT.glob('Core/Sources/CensorCore/*.swift')) + sorted(ROOT.glob('Core/Sources/CensorDSP/*.c'))
files = [path.relative_to(ROOT).as_posix() for path in sources]
resources = ['FckCensor/Assets.xcassets']
for file in files:
    file_type = 'sourcecode.c.c' if file.endswith('.c') else 'sourcecode.swift'
    obj('file:' + file, f'isa = PBXFileReference; lastKnownFileType = {file_type}; path = {quoted(file)}; sourceTree = SOURCE_ROOT;')
    obj('build:' + file, f'isa = PBXBuildFile; fileRef = {ident("file:" + file)};')
for file in resources:
    obj('file:' + file, f'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = {quoted(file)}; sourceTree = SOURCE_ROOT;')
    obj('build:' + file, f'isa = PBXBuildFile; fileRef = {ident("file:" + file)};')
obj('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = FckCensor.app; sourceTree = BUILT_PRODUCTS_DIR;')
obj('products', f'isa = PBXGroup; children = {refs(["product"])}; name = Products; sourceTree = "<group>";')
obj('main', f'isa = PBXGroup; children = {refs(["file:" + f for f in files + resources] + ["products"])}; sourceTree = "<group>";')
obj('sources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = {refs(["build:" + f for f in files])}; runOnlyForDeploymentPostprocessing = 0;')
for phase in ['resources', 'frameworks']:
    phase_files = refs(['build:' + f for f in resources]) if phase == 'resources' else '()'
    obj(phase, f'isa = PBX{phase.title()}BuildPhase; buildActionMask = 2147483647; files = {phase_files}; runOnlyForDeploymentPostprocessing = 0;')
obj('target', f'isa = PBXNativeTarget; buildConfigurationList = {ident("target-config")}; buildPhases = {refs(["sources", "frameworks", "resources"])}; buildRules = (); dependencies = (); name = FckCensor; productName = FckCensor; productReference = {ident("product")}; productType = "com.apple.product-type.application";')
for owner in ['project', 'target']:
    for config in ['Debug', 'Release']:
        if owner == 'project':
            settings = 'CLANG_ENABLE_MODULES = YES; CLANG_C_LANGUAGE_STANDARD = gnu11; SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 16.0; SWIFT_VERSION = 5.0;'
            settings += ' SWIFT_OPTIMIZATION_LEVEL = "-Onone"; DEBUG_INFORMATION_FORMAT = dwarf;' if config == 'Debug' else ' SWIFT_OPTIMIZATION_LEVEL = "-O"; DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";'
        else:
            settings = 'CODE_SIGN_STYLE = Automatic; GENERATE_INFOPLIST_FILE = NO; INFOPLIST_FILE = FckCensor/Info.plist; PRODUCT_BUNDLE_IDENTIFIER = org.fcensor.FckCensor; PRODUCT_NAME = "$(TARGET_NAME)"; ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon; TARGETED_DEVICE_FAMILY = "1,2"; SUPPORTED_PLATFORMS = "iphoneos iphonesimulator"; SUPPORTS_MACCATALYST = NO; SWIFT_EMIT_LOC_STRINGS = YES; LD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/Frameworks";'
            settings += ' SWIFT_OBJC_BRIDGING_HEADER = "FckCensor/Bridging-Header.h";'
            settings += ' HEADER_SEARCH_PATHS = ("$(inherited)", "$(SRCROOT)/Core/Sources/CensorDSP/include");'
        obj(owner + config, f'isa = XCBuildConfiguration; buildSettings = {{ {settings} }}; name = {config};')
    obj(owner + '-config', f'isa = XCConfigurationList; buildConfigurations = {refs([owner + "Debug", owner + "Release"])}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
obj('project', f'isa = PBXProject; attributes = {{ BuildIndependentTargetsInParallel = YES; LastUpgradeCheck = 1520; }}; buildConfigurationList = {ident("project-config")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = ru; hasScannedForEncodings = 0; knownRegions = (ru, en, Base); mainGroup = {ident("main")}; productRefGroup = {ident("products")}; projectDirPath = ""; projectRoot = ""; targets = {refs(["target"])};')
project = ROOT / 'FckCensor.xcodeproj'
project.mkdir(exist_ok=True)
(project / 'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' + '\n'.join(objects) + f'\n}}; rootObject = {ident("project")}; }}\n', encoding='utf-8')
schemes = project / 'xcshareddata' / 'xcschemes'
schemes.mkdir(parents=True, exist_ok=True)
reference = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{ident("target")}" BuildableName="FckCensor.app" BlueprintName="FckCensor" ReferencedContainer="container:FckCensor.xcodeproj"/>'
(schemes / 'FckCensor.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1520" version="1.3">
 <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction>
 <TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"/>
 <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction>
 <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></ProfileAction>
 <AnalyzeAction buildConfiguration="Debug"/>
 <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''', encoding='utf-8')
print(f'Generated {project} ({len(files)} source files)')
