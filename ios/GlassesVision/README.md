# Glasses Vision for iPhone

A native two-tab companion for the item-memory server: **Camera** for arming the glasses and following photo uploads, and **Catalog** for reviewing, naming, categorizing and merging items.

## Configure locally

Requirements: Xcode, XcodeGen, a physical iPhone with Developer Mode enabled, compatible Meta glasses, and a Meta Wearables developer application. The SDK version is pinned in `project.yml` and `Package.resolved`.

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

Fill in your Apple development team, bundle identifier, Meta application ID and Meta client token in **`Config/Local.xcconfig` only**. That file is ignored. The checked-in template contains no credentials. The bundle identifier, URL callback registration and Meta configuration must agree with your developer setup. SDK client configuration is embedded in the installed app; do not use a server-side API secret here.

Leave the server URL build settings blank and configure your private HTTPS catalog address in **Catalog → Server**. Legacy video streaming has its own server setting. Optional URL defaults can be set in the local xcconfig; Xcode treats `//` as a comment, so escape that sequence using `/$()/` when assigning a URL there.

## Build for a physical device

```sh
xcodegen generate
mkdir -p GlassesVision.xcodeproj/project.xcworkspace/xcshareddata/swiftpm
cp Package.resolved GlassesVision.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
xcodebuild -project GlassesVision.xcodeproj -scheme GlassesVision \
  -destination 'generic/platform=iOS' -derivedDataPath build \
  -allowProvisioningUpdates build
```

Open the generated project and select your connected iPhone for installation. Do not use a simulator for this project. Generated projects, signing material, builds, device preferences and local settings are not committed.

## Capture and processing

- Arm the camera, then use the glasses' physical camera button. Arming alone does not take a photo.
- A quick preview and its full-resolution original share one stable card. With dual capture they are separate exposures, not an early thumbnail of precisely the same exposure.
- Previews are prioritized on the phone-to-server link. Progress describes upload/processing stages, not a guarantee of instant glasses-to-phone delivery.
- Full originals are queued on the server. Items link directly into Catalog; human names, categories and merges are retained.
- **Retry processing** reuses the server's original instead of uploading another copy. Pending/complete receipts are recovered after ambiguous network errors.

Source includes standalone native Swift fixtures guarded by test compilation flags, plus a loopback HTTP fixture under `tests/`. These are not simulator tests or proof of physical-glasses timing. The backend's README documents the server and its tests.

## Privacy

No developer tokens, server API keys, saved login files, footage, inventory databases or signing certificates belong in Git. When Astra is selected on the server, photo originals are sent to OpenAI using the server's authenticated Codex session. Keep the server on a private, access-controlled network; the development API does not implement application-level authentication.
