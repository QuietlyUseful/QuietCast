require 'xcodeproj'
require 'fileutils'

root = File.expand_path('..', __dir__)
project_path = File.join(root, 'QuietCast.xcodeproj')
quietly_useful_team_id = 'T5K2VTTENX'

# `CURRENT_PROJECT_VERSION` used to be the literal '1' below, and this script
# deletes and rewrites the whole project on every run — so any number bumped by
# hand in Xcode was gone the next time anyone added a file. App Store Connect
# refuses an upload whose bundle version is not higher than the last one it
# holds for that marketing version, so the trap is not a build error: it is an
# upload rejected after a full archive.
#
# The number now lives in `BUILD_NUMBER` at the repo root, which this script
# reads and never writes. Bump that one line before cutting an archive, or set
# QUIETCAST_BUILD_NUMBER in the environment for a one-off.
build_number_file = File.join(root, 'BUILD_NUMBER')
build_number = ENV['QUIETCAST_BUILD_NUMBER']
build_number ||= File.read(build_number_file).strip if File.exist?(build_number_file)
build_number ||= '1'
unless build_number.match?(/\A\d+\z/)
  abort "BUILD_NUMBER must be a whole number, got #{build_number.inspect}"
end
puts "CURRENT_PROJECT_VERSION = #{build_number}"

FileUtils.rm_rf(project_path)

project = Xcodeproj::Project.new(project_path)
project.root_object.attributes['LastUpgradeCheck'] = '2660'
project.root_object.attributes['LastSwiftUpdateCheck'] = '2660'
# **The development language is British English**, and `en-GB` is listed
# explicitly beside it: QuietCast's own copy says "Favourite", "Personalise" and
# "Offline behaviour", and without a region-specific catalogue every American
# reader gets those as the base strings and reads them as typos. `en` stays the
# development region so the source strings remain the keys.
#
# Arabic brings right-to-left layout with it. SwiftUI mirrors leading/trailing
# automatically; what it cannot mirror is anything positioned by hand — see
# `MiniPlayerBar.titleMaxWidth(for:)` and the marquee, which are the two places
# in this app that compute geometry themselves.
# `en-GB` carries no values of its own — the source strings *are* British, so
# it falls back to them and exists only to make the split explicit. `en-US`
# holds the Americanisations, which is the half that was actually missing:
# "Favourite" and "Personalise" read as typos to most of the English-speaking
# App Store.
LOCALISATIONS = %w[en-GB en-US ar de es fr it nl pt-BR tr].freeze
project.root_object.known_regions = %w[en Base] + LOCALISATIONS

main_group = project.main_group
app_group = main_group.new_group('QuietCast', 'QuietCast')
core_group = main_group.new_group('QuietCastCore', 'QuietCastCore')
tests_group = main_group.new_group('QuietCastTests', 'QuietCastTests')
ui_tests_group = main_group.new_group('QuietCastUITests', 'QuietCastUITests')
watch_group = main_group.new_group('QuietCastWatch', 'QuietCastWatch')

core_target = project.new_target(:framework, 'QuietCastCore', :ios, '26.0')
app_target = project.new_target(:application, 'QuietCast', :ios, '26.0')
test_target = project.new_target(:unit_test_bundle, 'QuietCastTests', :ios, '26.0')
# Drives the real app with real taps against the public demo servers the App
# Review notes name. It is in a scheme of its own (`QuietCastUITests`) and not
# in the `QuietCast` scheme's test action: it needs the network, a signed
# simulator build (for the keychain) and several minutes, none of which the
# unit suite may depend on. See docs/quietcast-runbook.md.
ui_test_target = project.new_target(:ui_test_bundle, 'QuietCastUITests', :ios, '26.0')
# Modern single-target watch app — no separate WatchKit Extension target, the
# way Apple's own template has worked since watchOS 6. It deliberately does
# not depend on QuietCastCore: it holds no server credentials and no playback
# engine of its own, only a WatchConnectivity mirror of the phone, so nothing
# it needs pulls in the keychain/CarPlay/download machinery Core carries.
watch_target = project.new_target(:application, 'QuietCastWatch', :watchos, '26.0')

# The widgets (1.3 F6): an app extension. It links nothing from
# QuietCastCore: a widget has a tight memory limit and needs one small file
# of it, which is compiled into it directly, as the Watch's payload files are.
widget_group = main_group.new_group('QuietCastWidgets', 'QuietCastWidgets')
widget_target = project.new_target(:app_extension, 'QuietCastWidgets', :ios, '26.0')

app_target.add_dependency(core_target)
app_target.add_dependency(watch_target)
app_target.add_dependency(widget_target)
test_target.add_dependency(core_target)
test_target.add_dependency(app_target)
ui_test_target.add_dependency(app_target)
app_target.frameworks_build_phase.add_file_reference(core_target.product_reference)
test_target.frameworks_build_phase.add_file_reference(core_target.product_reference)

embed_frameworks_phase = app_target.new_copy_files_build_phase('Embed Frameworks')
embed_frameworks_phase.symbol_dst_subfolder_spec = :frameworks
embed_core_build_file = embed_frameworks_phase.add_file_reference(core_target.product_reference)
embed_core_build_file.settings = {
  'ATTRIBUTES' => ['CodeSignOnCopy', 'RemoveHeadersOnCopy']
}

# dstSubfolderSpec 16 (:products_directory) with an explicit Watch subpath is
# what Xcode's own "Embed Watch Content" phase uses for a modern single-target
# watch app — there is no dedicated symbol for it in this gem version.
embed_watch_phase = app_target.new_copy_files_build_phase('Embed Watch Content')
embed_watch_phase.symbol_dst_subfolder_spec = :products_directory
embed_watch_phase.dst_path = '$(CONTENTS_FOLDER_PATH)/Watch'
embed_watch_build_file = embed_watch_phase.add_file_reference(watch_target.product_reference)
embed_watch_build_file.settings = {
  'ATTRIBUTES' => ['RemoveHeadersOnCopy']
}

# Where Xcode's own "Embed Foundation Extensions" phase puts an extension.
embed_extensions_phase = app_target.new_copy_files_build_phase('Embed Foundation Extensions')
embed_extensions_phase.symbol_dst_subfolder_spec = :plug_ins
embed_widget_build_file = embed_extensions_phase.add_file_reference(widget_target.product_reference)
embed_widget_build_file.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }

def add_files(group, target, base, pattern, resources: false)
  Dir.glob(File.join(base, pattern)).sort.each do |path|
    next if File.directory?(path)
    relative = path.sub("#{base}/", '')
    parent = group
    parts = relative.split('/')
    parts[0...-1].each do |part|
      parent = parent.groups.find { |g| g.display_name == part } || parent.new_group(part, part)
    end
    file_ref = parent.new_file(path)
    if resources
      target.resources_build_phase.add_file_reference(file_ref)
    else
      target.source_build_phase.add_file_reference(file_ref)
    end
  end
end

add_files(core_group, core_target, root, 'QuietCastCore/**/*.swift')

# Core has a catalogue of its own because it is a **separate framework bundle**.
# `String(localized:)` resolves against `Bundle.main` by default, which from
# inside Core is the app — so a Core string looked up without an explicit bundle
# silently falls back to its key. See `CoreStrings`.
core_strings = File.join(root, 'QuietCastCore/Localizable.xcstrings')
if File.exist?(core_strings)
  core_target.resources_build_phase.add_file_reference(core_group.new_file(core_strings))
end
add_files(app_group, app_target, root, 'QuietCast/**/*.swift')
add_files(tests_group, test_target, root, 'QuietCastTests/**/*.swift')
add_files(ui_tests_group, ui_test_target, root, 'QuietCastUITests/**/*.swift')
add_files(watch_group, watch_target, root, 'QuietCastWatch/**/*.swift')
add_files(widget_group, widget_target, root, 'QuietCastWidgets/**/*.swift')
# The one Core file the widgets read with: see `WidgetSnapshot`.
widget_shared_group = widget_group.new_group('Shared', 'QuietCastCore/Widgets')
widget_target.source_build_phase.add_file_reference(
  widget_shared_group.new_file(File.join(root, 'QuietCastCore/Widgets/WidgetSnapshot.swift'))
)
# A bundle of its own, so a catalogue and a privacy manifest of its own.
%w[Localizable.xcstrings PrivacyInfo.xcprivacy].each do |name|
  path = File.join(root, 'QuietCastWidgets', name)
  next unless File.exist?(path)
  widget_target.resources_build_phase.add_file_reference(widget_group.new_file(path))
end
widget_entitlements_path = File.join(root, 'QuietCastWidgets/QuietCastWidgets.entitlements')
widget_group.new_file(widget_entitlements_path) if File.exist?(widget_entitlements_path)
widget_target.frameworks_build_phase.add_file_reference(
  project.frameworks_group.new_file('System/Library/Frameworks/WidgetKit.framework', :sdk_root)
)
widget_target.frameworks_build_phase.add_file_reference(
  project.frameworks_group.new_file('System/Library/Frameworks/SwiftUI.framework', :sdk_root)
)

# `AppShortcuts.xcstrings` is the Siri phrase table. It is written by
# `tools/l10n/shortcuts.py`, not by hand and not by the compiler: without it
# the build trains Siri on the English phrases in every language.
#
# `InfoPlist.xcstrings` is the permission prompt. `Info.plist` holds one
# sentence, in English, and iOS shows that sentence to everybody unless this
# table says otherwise: the one moment the app asks for something was the one
# screen left untranslated.
['QuietCast/Assets.xcassets', 'QuietCast/PrivacyInfo.xcprivacy',
 'QuietCast/Localizable.xcstrings', 'QuietCast/AppShortcuts.xcstrings',
 'QuietCast/InfoPlist.xcstrings'].each do |resource|
  path = File.join(root, resource)
  next unless File.exist?(path)
  file_ref = app_group.new_file(path)
  app_target.resources_build_phase.add_file_reference(file_ref)
end

# Every bundle that ships code carries a privacy manifest of its own
# (pre-submission hardening R2). Apple's required-reason check names the binary
# it found a call in, and Core, the framework that does all the work, reads and
# writes UserDefaults; the app's manifest was the only one. The Watch app calls
# none of the listed APIs, and its manifest says so. `qc release` checks all
# three are in the built app.
[[core_target, core_group, 'QuietCastCore/PrivacyInfo.xcprivacy'],
 [watch_target, watch_group, 'QuietCastWatch/PrivacyInfo.xcprivacy']].each do |target, group, resource|
  path = File.join(root, resource)
  next unless File.exist?(path)
  target.resources_build_phase.add_file_reference(group.new_file(path))
end

# The StoreKit configuration is **not shipped in the app**. The `QuietCast`
# scheme points at it, so a run from Xcode can buy QuietCast Pro without the
# App Store (free, instant, and nothing to do with a real Apple Account), and
# the unit test bundle carries a copy so `SKTestSession` can load it. Its
# product identifier must match `StoreKitPurchases.proProductID` and the
# product created in App Store Connect.
storekit_path = File.join(root, 'QuietCast/QuietCast.storekit')
if File.exist?(storekit_path)
  storekit_ref = app_group.new_file(storekit_path)
  test_target.resources_build_phase.add_file_reference(storekit_ref)
end

# The watch app needs an asset catalog of its own. App Store Connect rejects the
# archive without one — a watch app with no icons fails upload twice over, once
# as "No icons found ... includes entries for CFBundleIconFiles" (90391) and once
# as "A value for the Info.plist key 'CFBundleIconName' is missing" (90713).
# Those keys are written by the asset catalog compiler, not by hand in
# Info.plist. The catalog holds the same 1024×1024 artwork as the phone app;
# watchOS derives every rendered size from it, and the image is already
# alpha-free as watch icons require.
#
# Do not chase CFBundleIconFiles by adding a legacy per-size watch icon set
# (role/subtype entries for 38mm…49mm). That was tried: actool in Xcode 26 emits
# exactly the same Info.plist for it as for the single 1024 entry —
# CFBundleIcons → CFBundlePrimaryIcon → CFBundleIconName and nothing else, with
# no loose PNGs in the bundle either way. CFBundleIconFiles is simply not
# producible for watchOS any more; 90391 is legacy wording for "this bundle has
# no icon at all". The single 1024×1024 entry below is what Xcode 26's own
# watchOS App template generates.
watch_assets_path = File.join(root, 'QuietCastWatch/Assets.xcassets')
if File.exist?(watch_assets_path)
  file_ref = watch_group.new_file(watch_assets_path)
  watch_target.resources_build_phase.add_file_reference(file_ref)
end

# The Watch app is a bundle of its own, so it needs a catalogue of its own:
# `Text("Nothing playing")` on the watch looks in the *watch* app's strings,
# and the phone's translations are not there. It has three sentences and all
# three were English on every wrist.
watch_strings_path = File.join(root, 'QuietCastWatch/Localizable.xcstrings')
if File.exist?(watch_strings_path)
  file_ref = watch_group.new_file(watch_strings_path)
  watch_target.resources_build_phase.add_file_reference(file_ref)
end

# The watch target links nothing from QuietCastCore, but the two files that
# describe the WatchConnectivity payload need to exist on both sides of that
# connection. They are pure Foundation/Codable with no platform-specific
# import, so rather than pull the whole framework onto watchOS, the same two
# files are compiled a second time directly into the watch target — already
# picked up once above for `core_target` via the QuietCastCore glob.
watch_shared_group = watch_group.new_group('Shared', 'QuietCastCore/Watch')
%w[WatchNowPlayingPayload.swift WatchCommand.swift].each do |name|
  path = File.join(root, 'QuietCastCore/Watch', name)
  next unless File.exist?(path)
  file_ref = watch_shared_group.new_file(path)
  watch_target.source_build_phase.add_file_reference(file_ref)
end
# The showcase's cover drawing, for the App Store's Apple Watch picture
# (pre-submission hardening AR9): the design, its canvas, and the Core
# Graphics renderer. Every file is `#if DEBUG`, so a Release Watch app
# compiles nothing from them.
watch_showcase_group = watch_group.new_group('Showcase', 'QuietCastCore/Showcase')
%w[ShowcaseArtwork.swift ShowcaseCanvas.swift ShowcaseArtwork+Apple.swift].each do |name|
  path = File.join(root, 'QuietCastCore/Showcase', name)
  next unless File.exist?(path)
  watch_target.source_build_phase.add_file_reference(watch_showcase_group.new_file(path))
end

entitlements_path = File.join(root, 'QuietCast/QuietCast.entitlements')
app_group.new_file(entitlements_path) if File.exist?(entitlements_path)

project.targets.each do |target|
  target.build_configurations.each do |config|
    # The watch target is watchOS-only — WATCHOS_DEPLOYMENT_TARGET was already
    # set by `new_target`'s own deployment_target argument, and
    # TARGETED_DEVICE_FAMILY '4' (Watch) is set in its own block below. Every
    # other target here is iPhone-only, hence the two lines guarded out below.
    unless target == watch_target
      # **26.0.** This was 26.1, because `tabViewBottomAccessory(isEnabled:
      # content:)` is 26.1-only and is the overload that keeps an empty glass
      # bar off the screen when nothing is playing. That is now behind an
      # `#available` in `View.miniPlayerAccessory` — 26.1 gets `isEnabled:` and
      # behaves exactly as before, 26.0 gets the plain overload and wears the
      # empty capsule. Read the doc comment there before changing either.
      #
      # Nothing else in the tree blocked 26.0, measured on 2026-09-06 by
      # lowering this line and building.
      #
      # Lowering to iOS 18 is a larger piece of work again:
      # `tabBarMinimizeBehavior`, `Glass`, `scrollEdgeEffectStyle` and
      # `.navigationTransition(.zoom:)` would each need a fallback.
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '26.0'
      # iPhone only. The xcodeproj gem defaults to "1,2", which made Xcode warn
      # that an iPad build must support all four orientations while Info.plist
      # declares portrait only. QuietCast is designed for iPhone and CarPlay —
      # every layout in the design project is a 402pt phone — so the honest fix is
      # not to claim iPad support rather than to unlock rotations nothing is laid
      # out for.
      config.build_settings['TARGETED_DEVICE_FAMILY'] = '1'
    end
    # Xcode 26's "Update to recommended settings" prompt. Set here rather than
    # accepted in the UI, because the project is regenerated from this script and
    # anything applied by hand would be lost on the next run.
    config.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'YES'
    # What populates the String Catalogs. Without it, `xcodebuild` compiles the
    # catalogue but never extracts anything into it, so a new `Text("…")` is
    # simply missing at runtime in every language — and missing *silently*,
    # falling back to the key, which reads as correct English and is invisible
    # until somebody switches the phone to German.
    config.build_settings['SWIFT_EMIT_LOC_STRINGS'] = 'YES'
    config.build_settings['LOCALIZATION_PREFERS_STRING_CATALOGS'] = 'YES'
    config.build_settings['ENABLE_MODULE_VERIFIER'] = 'YES'
    config.build_settings['GCC_WARN_INHIBIT_ALL_WARNINGS'] = 'NO'
    config.build_settings['CLANG_ENABLE_OBJC_WEAK'] = 'YES'
    config.build_settings['CLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER'] = 'YES'
    config.build_settings['SWIFT_VERSION'] = '6.0'
    config.build_settings['MARKETING_VERSION'] = '1.3.2'
    config.build_settings['CURRENT_PROJECT_VERSION'] = build_number
    config.build_settings['CODE_SIGN_STYLE'] = 'Automatic'
    config.build_settings['GENERATE_INFOPLIST_FILE'] = 'NO'
  end
end

app_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast'
  config.build_settings['INFOPLIST_FILE'] = 'QuietCast/Info.plist'
  config.build_settings['PRODUCT_NAME'] = 'QuietCast'
  config.build_settings['DEVELOPMENT_TEAM'] = quietly_useful_team_id
  config.build_settings['ENABLE_BACKGROUND_AUDIO'] = 'YES'
  config.build_settings['ASSETCATALOG_COMPILER_APPICON_NAME'] = 'AppIcon'
  config.build_settings['ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME'] = 'AccentColor'
  config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'QuietCast/QuietCast.entitlements'
end

watch_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast.watchkitapp'
  config.build_settings['INFOPLIST_FILE'] = 'QuietCastWatch/Info.plist'
  config.build_settings['PRODUCT_NAME'] = 'QuietCastWatch'
  config.build_settings['DEVELOPMENT_TEAM'] = quietly_useful_team_id
  config.build_settings['TARGETED_DEVICE_FAMILY'] = '4'
  # Without this the catalog above still compiles, but nothing tells actool
  # which set is the app icon, so CFBundleIconName is never written and the
  # upload is rejected.
  config.build_settings['ASSETCATALOG_COMPILER_APPICON_NAME'] = 'AppIcon'
  config.build_settings['ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES'] = 'YES'
  config.build_settings['SKIP_INSTALL'] = 'YES'
end

widget_target.build_configurations.each do |config|
  # An extension's identifier must begin with its app's.
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast.widgets'
  config.build_settings['INFOPLIST_FILE'] = 'QuietCastWidgets/Info.plist'
  config.build_settings['PRODUCT_NAME'] = 'QuietCastWidgets'
  config.build_settings['DEVELOPMENT_TEAM'] = quietly_useful_team_id
  config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'QuietCastWidgets/QuietCastWidgets.entitlements'
  config.build_settings['SKIP_INSTALL'] = 'YES'
  config.build_settings['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
  config.build_settings['LD_RUNPATH_SEARCH_PATHS'] = ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks']
  # No module verifier: that setting is for frameworks.
  config.build_settings['ENABLE_MODULE_VERIFIER'] = 'NO'
end

project.root_object.attributes['TargetAttributes'] ||= {}
project.root_object.attributes['TargetAttributes'][widget_target.uuid] ||= {}
project.root_object.attributes['TargetAttributes'][widget_target.uuid]['DevelopmentTeam'] = quietly_useful_team_id
project.root_object.attributes['TargetAttributes'][widget_target.uuid]['ProvisioningStyle'] = 'Automatic'
project.root_object.attributes['TargetAttributes'][app_target.uuid] ||= {}
project.root_object.attributes['TargetAttributes'][app_target.uuid]['DevelopmentTeam'] = quietly_useful_team_id
project.root_object.attributes['TargetAttributes'][app_target.uuid]['ProvisioningStyle'] = 'Automatic'
project.root_object.attributes['TargetAttributes'][watch_target.uuid] ||= {}
project.root_object.attributes['TargetAttributes'][watch_target.uuid]['DevelopmentTeam'] = quietly_useful_team_id
project.root_object.attributes['TargetAttributes'][watch_target.uuid]['ProvisioningStyle'] = 'Automatic'

core_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast.core'
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
  config.build_settings['PRODUCT_NAME'] = 'QuietCastCore'
end

test_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast.tests'
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
  config.build_settings['PRODUCT_NAME'] = 'QuietCastTests'
  config.build_settings['TEST_HOST'] = '$(BUILT_PRODUCTS_DIR)/QuietCast.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/QuietCast'
  config.build_settings['BUNDLE_LOADER'] = '$(TEST_HOST)'
end

ui_test_target.build_configurations.each do |config|
  config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'uk.co.quietlyuseful.quietcast.uitests'
  config.build_settings['GENERATE_INFOPLIST_FILE'] = 'YES'
  config.build_settings['PRODUCT_NAME'] = 'QuietCastUITests'
  config.build_settings['TEST_TARGET_NAME'] = 'QuietCast'
  config.build_settings['DEVELOPMENT_TEAM'] = quietly_useful_team_id
end
project.root_object.attributes['TargetAttributes'][ui_test_target.uuid] ||= {}
project.root_object.attributes['TargetAttributes'][ui_test_target.uuid]['TestTargetID'] = app_target.uuid
project.root_object.attributes['TargetAttributes'][ui_test_target.uuid]['DevelopmentTeam'] = quietly_useful_team_id
project.root_object.attributes['TargetAttributes'][ui_test_target.uuid]['ProvisioningStyle'] = 'Automatic'

project.save

scheme_dir = File.join(project_path, 'xcshareddata', 'xcschemes')
FileUtils.mkdir_p(scheme_dir)
scheme_path = File.join(scheme_dir, 'QuietCast.xcscheme')
File.write(scheme_path, <<~XML)
  <?xml version="1.0" encoding="UTF-8"?>
  <Scheme
     LastUpgradeVersion = "2660"
     version = "1.7">
     <BuildAction
        parallelizeBuildables = "YES"
        buildImplicitDependencies = "YES">
        <BuildActionEntries>
           <BuildActionEntry
              buildForTesting = "YES"
              buildForRunning = "YES"
              buildForProfiling = "YES"
              buildForArchiving = "YES"
              buildForAnalyzing = "YES">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{app_target.uuid}"
                 BuildableName = "QuietCast.app"
                 BlueprintName = "QuietCast"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </BuildActionEntry>
           <BuildActionEntry
              buildForTesting = "YES"
              buildForRunning = "NO"
              buildForProfiling = "NO"
              buildForArchiving = "NO"
              buildForAnalyzing = "NO">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{test_target.uuid}"
                 BuildableName = "QuietCastTests.xctest"
                 BlueprintName = "QuietCastTests"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </BuildActionEntry>
        </BuildActionEntries>
     </BuildAction>
     <TestAction
        buildConfiguration = "Debug"
        selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
        selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
        shouldUseLaunchSchemeArgsEnv = "YES">
        <Testables>
           <TestableReference
              skipped = "NO"
              parallelizable = "YES">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{test_target.uuid}"
                 BuildableName = "QuietCastTests.xctest"
                 BlueprintName = "QuietCastTests"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </TestableReference>
        </Testables>
     </TestAction>
     <LaunchAction
        buildConfiguration = "Debug"
        selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
        selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
        launchStyle = "0"
        useCustomWorkingDirectory = "NO"
        ignoresPersistentStateOnLaunch = "NO"
        debugDocumentVersioning = "YES"
        debugServiceExtension = "internal"
        allowLocationSimulation = "YES">
        <BuildableProductRunnable
           runnableDebuggingMode = "0">
           <BuildableReference
              BuildableIdentifier = "primary"
              BlueprintIdentifier = "#{app_target.uuid}"
              BuildableName = "QuietCast.app"
              BlueprintName = "QuietCast"
              ReferencedContainer = "container:QuietCast.xcodeproj">
           </BuildableReference>
        </BuildableProductRunnable>
        <StoreKitConfigurationFileReference
           identifier = "../../QuietCast/QuietCast.storekit">
        </StoreKitConfigurationFileReference>
     </LaunchAction>
     <ProfileAction
        buildConfiguration = "Release"
        shouldUseLaunchSchemeArgsEnv = "YES"
        savedToolIdentifier = ""
        useCustomWorkingDirectory = "NO"
        debugDocumentVersioning = "YES">
        <BuildableProductRunnable
           runnableDebuggingMode = "0">
           <BuildableReference
              BuildableIdentifier = "primary"
              BlueprintIdentifier = "#{app_target.uuid}"
              BuildableName = "QuietCast.app"
              BlueprintName = "QuietCast"
              ReferencedContainer = "container:QuietCast.xcodeproj">
           </BuildableReference>
        </BuildableProductRunnable>
     </ProfileAction>
     <AnalyzeAction buildConfiguration = "Debug"></AnalyzeAction>
     <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"></ArchiveAction>
  </Scheme>
XML

watch_scheme_path = File.join(scheme_dir, 'QuietCastWatch.xcscheme')
File.write(watch_scheme_path, <<~XML)
  <?xml version="1.0" encoding="UTF-8"?>
  <Scheme
     LastUpgradeVersion = "2660"
     version = "1.7">
     <BuildAction
        parallelizeBuildables = "YES"
        buildImplicitDependencies = "YES">
        <BuildActionEntries>
           <BuildActionEntry
              buildForTesting = "YES"
              buildForRunning = "YES"
              buildForProfiling = "YES"
              buildForArchiving = "YES"
              buildForAnalyzing = "YES">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{watch_target.uuid}"
                 BuildableName = "QuietCastWatch.app"
                 BlueprintName = "QuietCastWatch"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </BuildActionEntry>
        </BuildActionEntries>
     </BuildAction>
     <LaunchAction
        buildConfiguration = "Debug"
        selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
        selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
        launchStyle = "0"
        useCustomWorkingDirectory = "NO"
        ignoresPersistentStateOnLaunch = "NO"
        debugDocumentVersioning = "YES"
        debugServiceExtension = "internal"
        allowLocationSimulation = "YES">
        <BuildableProductRunnable
           runnableDebuggingMode = "0">
           <BuildableReference
              BuildableIdentifier = "primary"
              BlueprintIdentifier = "#{watch_target.uuid}"
              BuildableName = "QuietCastWatch.app"
              BlueprintName = "QuietCastWatch"
              ReferencedContainer = "container:QuietCast.xcodeproj">
           </BuildableReference>
        </BuildableProductRunnable>
     </LaunchAction>
     <ProfileAction
        buildConfiguration = "Release"
        shouldUseLaunchSchemeArgsEnv = "YES"
        savedToolIdentifier = ""
        useCustomWorkingDirectory = "NO"
        debugDocumentVersioning = "YES">
        <BuildableProductRunnable
           runnableDebuggingMode = "0">
           <BuildableReference
              BuildableIdentifier = "primary"
              BlueprintIdentifier = "#{watch_target.uuid}"
              BuildableName = "QuietCastWatch.app"
              BlueprintName = "QuietCastWatch"
              ReferencedContainer = "container:QuietCast.xcodeproj">
           </BuildableReference>
        </BuildableProductRunnable>
     </ProfileAction>
     <AnalyzeAction buildConfiguration = "Debug"></AnalyzeAction>
     <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"></ArchiveAction>
  </Scheme>
XML

# The UI tests' own scheme. Building it builds the app (and, through the app,
# Core and the Watch app) and the UI test bundle; its test action runs only
# the UI tests. Kept apart from `QuietCast` so `xcodebuild test -scheme
# QuietCast` stays the unit suite: offline, unsigned and under a minute.
ui_scheme_path = File.join(scheme_dir, 'QuietCastUITests.xcscheme')
File.write(ui_scheme_path, <<~XML)
  <?xml version="1.0" encoding="UTF-8"?>
  <Scheme
     LastUpgradeVersion = "2660"
     version = "1.7">
     <BuildAction
        parallelizeBuildables = "YES"
        buildImplicitDependencies = "YES">
        <BuildActionEntries>
           <BuildActionEntry
              buildForTesting = "YES"
              buildForRunning = "YES"
              buildForProfiling = "NO"
              buildForArchiving = "NO"
              buildForAnalyzing = "NO">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{app_target.uuid}"
                 BuildableName = "QuietCast.app"
                 BlueprintName = "QuietCast"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </BuildActionEntry>
           <BuildActionEntry
              buildForTesting = "YES"
              buildForRunning = "NO"
              buildForProfiling = "NO"
              buildForArchiving = "NO"
              buildForAnalyzing = "NO">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{ui_test_target.uuid}"
                 BuildableName = "QuietCastUITests.xctest"
                 BlueprintName = "QuietCastUITests"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </BuildActionEntry>
        </BuildActionEntries>
     </BuildAction>
     <TestAction
        buildConfiguration = "Debug"
        selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
        selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
        shouldUseLaunchSchemeArgsEnv = "YES">
        <Testables>
           <TestableReference
              skipped = "NO"
              parallelizable = "NO">
              <BuildableReference
                 BuildableIdentifier = "primary"
                 BlueprintIdentifier = "#{ui_test_target.uuid}"
                 BuildableName = "QuietCastUITests.xctest"
                 BlueprintName = "QuietCastUITests"
                 ReferencedContainer = "container:QuietCast.xcodeproj">
              </BuildableReference>
           </TestableReference>
        </Testables>
     </TestAction>
     <LaunchAction
        buildConfiguration = "Debug"
        selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
        selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
        launchStyle = "0"
        useCustomWorkingDirectory = "NO"
        ignoresPersistentStateOnLaunch = "NO"
        debugDocumentVersioning = "YES"
        debugServiceExtension = "internal"
        allowLocationSimulation = "YES">
        <BuildableProductRunnable
           runnableDebuggingMode = "0">
           <BuildableReference
              BuildableIdentifier = "primary"
              BlueprintIdentifier = "#{app_target.uuid}"
              BuildableName = "QuietCast.app"
              BlueprintName = "QuietCast"
              ReferencedContainer = "container:QuietCast.xcodeproj">
           </BuildableReference>
        </BuildableProductRunnable>
     </LaunchAction>
     <AnalyzeAction buildConfiguration = "Debug"></AnalyzeAction>
     <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"></ArchiveAction>
  </Scheme>
XML
