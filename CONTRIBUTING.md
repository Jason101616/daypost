# Contributing

Daypost is licensed under the [GNU GPL, version 3 or later](LICENSE), and
contributions are accepted under the same licence. Please open an issue before
starting a larger change.

## Setup

Follow **Build** in the [README](README.md). `project.yml` is the source of the
Xcode project: edit it, then run `xcodegen generate`.

## Tests

The full command is under **Build** in the [README](README.md). Usually it is
enough to run the suites that cover your change:

```sh
swift test -Xswiftc -DUI_TEST_SUPPORT --filter Footprint
```

UI tests run from Xcode with the `LocalJournal-iOS-UITestHost` and
`LocalJournal-macOS-UITestHost` schemes.

## Guidelines

- Journal files are user data. Changes to storage, sync identity or file
  formats need a test that reads data written by the previous version.
- Use synthetic content in tests, fixtures, screenshots and bug reports. Never
  commit real journal entries, photos or location history.
- Keep signing details in `Config/Local.xcconfig`. Never commit team ids,
  certificates, provisioning profiles or API keys.
- Only add third-party code or assets with a compatible licence, and record
  them in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
