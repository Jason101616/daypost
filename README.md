<p align="center">
  <img src="Sources/LocalJournalApp/Assets.xcassets/AppIcon.appiconset/app-icon-256@2x.png" width="128" height="128" alt="Daypost app icon">
</p>

# Daypost

A private, local-first journal for iPhone and Mac, built with Swift 6 and
SwiftUI. The code still uses its working name, **LocalJournal**, for targets,
modules and file formats.

- Entries are readable Markdown plus JSON sidecars in your own iCloud Drive
  container or a local folder.
- Photos and videos are referenced from Apple Photos, or from folders you
  choose, rather than copied.
- An optional **Footprint** records stays and trips on device, and imports
  workout routes, GPX, KML, CSV and Google Timeline exports.
- **Trips** plans days on a map, by hand or from a travel guide, and compares
  the plan with the footprint afterwards.
- An optional AI draft writes a first version of a day with your own API key
  (Anthropic, OpenAI, Google Gemini, OpenRouter, xAI, Kimi or a compatible
  server).
- An optional **Assistant**, ported in part from [OpenMinis](https://github.com/OpenMinis/OpenMinis)
  (GPL-3.0): chat with your own provider, with tools for the journal, Footprint,
  Trips, Photos, Calendar, Reminders and Health, each asked for first and
  confirmed before it changes anything. Math in replies is typeset with SwiftMath.
- Widgets, a Live Activity, Shortcuts and a Control Center switch on iPhone.

[Website](https://jason101616.github.io/daypost-support/) ·
[App Store](https://apps.apple.com/app/id6786974821) ·
[Discord](https://discord.gg/rhCkUMNS4) ·
Support: <duz0.reg@gmail.com>

Copyright (C) 2026 Daypost contributors

Daypost is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version.

Daypost is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A
PARTICULAR PURPOSE. See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License along with
this program. If not, see <https://www.gnu.org/licenses/>.

## Screenshots

Taken in the iOS Simulator with invented demo content around public
landmarks. The pictures in the entries are generated illustrations.

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/journal.png" width="240" alt="Journal list"><br><sub>Journal list</sub></td>
    <td align="center"><img src="docs/screenshots/entry.png" width="240" alt="Entry with pictures"><br><sub>Entry with pictures</sub></td>
    <td align="center"><img src="docs/screenshots/footprint-day.png" width="240" alt="Footprint: a day"><br><sub>Footprint: a day</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="docs/screenshots/footprint-overview.png" width="240" alt="Footprint: all time"><br><sub>Footprint: all time</sub></td>
    <td align="center"><img src="docs/screenshots/trip-plan.png" width="240" alt="Trip plan"><br><sub>Trip plan</sub></td>
    <td align="center"><img src="docs/screenshots/year-summary.png" width="240" alt="Year summary"><br><sub>Year summary</sub></td>
  </tr>
</table>

## Requirements

- macOS 15 or later with a full Xcode that includes Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.45 or later
- iOS 17 or later on iPhone (background recording needs iOS 18)

## Build

The Xcode project is generated from `project.yml` and is not committed.

The first build downloads the TelemetryDeck package from GitHub.

```sh
brew install xcodegen
xcodegen generate
open LocalJournal.xcodeproj
```

Without an Apple Developer account, use the schemes without iCloud:
**LocalJournal-macOS-Local** on the Mac and **LocalJournal-iOS-Free** in the
simulator.

Command line, unsigned:

```sh
xcodebuild -project LocalJournal.xcodeproj -scheme LocalJournal-macOS-Local \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

```sh
xcodebuild -project LocalJournal.xcodeproj -scheme LocalJournal-iOS-Free \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Core and CloudKit-layer tests. Run `xcodegen generate` first, because some
tests read the generated project. The skipped ones check timing budgets meant for
optimised builds, and one imports 10,000 entries:

```sh
swift test -Xswiftc -DUI_TEST_SUPPORT \
  --skip 'LegacyImportScaleTests|SnapshotPerformanceTests|MediaIdentityPerformanceTests|testOrderingMeets2500And10000EntryBudgets|testRebuild2500EntriesMeetsOneSecondReleaseBudget|testStartupProjectionPreservesFullTextAndMeetsHalfSecondBudget|testTenThousandEntryTimelineSearchAndCommandBudgets|testPhase2DurableOneKilobyteAutosaveMeetsP95Budget'
```

## Signing and your own identifiers

`Config/Identity.xcconfig` holds placeholders. To sign a build, create
`Config/Local.xcconfig` (ignored by git):

```
DEVELOPMENT_TEAM = YOUR_TEAM_ID
DAYPOST_BUNDLE_ID_PREFIX = com.yourname.daypost
DAYPOST_ICLOUD_CONTAINER = iCloud.com.yourname.daypost
DAYPOST_APP_GROUP = group.com.yourname.daypost
```

| Setting | Used for |
| --- | --- |
| `DEVELOPMENT_TEAM` | Your Apple Developer team id |
| `DAYPOST_BUNDLE_ID_PREFIX` | Every bundle id, for example `<prefix>.LocalJournal` |
| `DAYPOST_ICLOUD_CONTAINER` | iCloud Documents and CloudKit container |
| `DAYPOST_APP_GROUP` | Data shared between the iPhone app and its widgets |

Two optional files, also ignored by git, are described by their examples:
`Config/Analytics.xcconfig` (usage analytics) and `Config/AIVendors.xcconfig`
(vendor-issued sign-in settings).

The apps receive the prefix, container and group through their Info.plist and read
them in `DaypostIdentity`. `swift test` uses the placeholders.

The official **LocalJournal-iOS** and **LocalJournal-macOS** targets need a
paid team with iCloud (Documents and CloudKit) enabled; the iPhone target also
needs HealthKit. See [docs/CLOUDKIT_SCHEMA.md](docs/CLOUDKIT_SCHEMA.md) for the
record type the shipping build uses.

`scripts/install-ios-device.sh` builds and installs on a connected iPhone; set
`FREE_PROVISIONING=1` to use the target without iCloud.

Please do not distribute a build under the Daypost name or icon.

## Architecture

| Path | Purpose |
| --- | --- |
| `Sources/LocalJournalApp/` | SwiftUI app for iPhone and Mac, platform integrations |
| `Sources/LocalJournalCore/` | Journal model, file persistence, footprint parsing, feature state |
| `Sources/LocalJournalCloudKit/` | CloudKit adapter, linked only by the official targets |
| `Sources/LocalJournalOfficial/` | Wiring that exists only in the iCloud builds |
| `Sources/DaypostShared/`, `Sources/DaypostWidgets/`, `Sources/DaypostShare/` | Live Activity, widget and share extensions |
| `Sources/LocalJournalSQLiteIdentityGuard/` | Small C shim that guards SQLite file identity |
| `Sources/*InternalSupport/`, `*AuditHost/`, `*FixtureSupport/` | Test and audit support |
| `ThirdParty/OpenMinis/` | AI provider and Assistant layer ported from OpenMinis (GPL-3.0); a local package the apps link |
| `Tests/` | Core, CloudKit and UI tests |
| `Config/`, `CloudKitSchema/` | Build settings, entitlements, schema intent |
| `project.yml` | XcodeGen source of the Xcode project |

`FileJournalRepository` is the storage authority of the shipping app: Markdown
and JSON files, written through a single-writer, compare-and-save path. A
SQLite-backed managed store with a CloudKit replica also lives in the tree; it
is groundwork and is not the active store. Types and tests with `Phase` in
their names belong to that staged work.

Feature notes: [Footprint](docs/FOOTPRINT.md),
[Trips](docs/TRIPS.md), [AI diary draft](docs/AI_DIARY_DRAFT.md),
[analytics events](docs/analytics-events.md).

## Privacy

- No Daypost server, account or advertising.
- Usage analytics (TelemetryDeck) is compiled in only when you supply
  `Config/Analytics.xcconfig`; a build from a fresh clone sends none. In a build
  that has it, it is on until turned off in Me › Privacy, and events carry no
  journal content, places or coordinates. Every event is listed in
  [docs/analytics-events.md](docs/analytics-events.md).
- Journal files stay on your devices and in your own iCloud. Photo originals
  stay in your Photos library.
- Location recording is off until you turn it on. Health workout routes stay on
  the iPhone and are never written to synced files.
- Maps, place search, place names and routes come from Apple's services, which
  receive the text or coordinates involved. Importing a trip from a link fetches
  that page.
- AI features are off until you add your own API key. They then send the text
  described in [docs/AI_DIARY_DRAFT.md](docs/AI_DIARY_DRAFT.md) and
  [docs/TRIPS.md](docs/TRIPS.md) to the provider you chose, never images or
  your footprint's coordinates. Model lists may be fetched from models.dev.

## Community

- Bugs and feature requests: GitHub Issues.
- Ideas and questions: GitHub Discussions.
- Chat: [join the Daypost Discord](https://discord.gg/rhCkUMNS4).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## Licence

GNU General Public License, version 3 or later; see [LICENSE](LICENSE).
Third-party material keeps its own licence and is listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
