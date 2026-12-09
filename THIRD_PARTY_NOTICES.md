# Third-party notices

## Lato fonts

`Sources/LocalJournalApp/Fonts/Lato-*.ttf`

Copyright (c) 2010-2014 by tyPoland Lukasz Dziedzic with Reserved Font Name
"Lato". Licensed under the SIL Open Font License, Version 1.1. The full text is
in [Sources/LocalJournalApp/Fonts/OFL.txt](Sources/LocalJournalApp/Fonts/OFL.txt).

## ThumbHash

`Sources/LocalJournalCore/ThumbHash.swift` is a Swift implementation of
[ThumbHash](https://github.com/evanw/thumbhash) by Evan Wallace.

```text
MIT License

Copyright (c) 2023 Evan Wallace

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## OpenMinis

- https://github.com/OpenMinis/OpenMinis, commit `1a71df0`
- Copyright (C) the OpenMinis authors
- GNU General Public License, version 3 (see `LICENSE`)
- Portions of Daypost are derived from it: `ThirdParty/OpenMinis/`. What was
  ported and changed is listed in `ThirdParty/OpenMinis/UPSTREAM.md`.
- Built into the iOS and macOS apps: AI drafts and Trips reach providers
  through the ported clients. The app says so under Settings > About
  ("Portions derived from OpenMinis (GPL-3.0)", with a link to the project).

## SwiftAnthropic

- https://github.com/jamesrochabrun/SwiftAnthropic, version 2.2.0
- MIT License (as stated by the project's README)
- Built into the iOS and macOS apps as a dependency of the OpenMinis port.

## swift-cmark

- https://github.com/swiftlang/swift-cmark, version 0.9.0
- BSD-2-Clause (cmark-gfm), as stated in the project's COPYING
- Built into the iOS and macOS apps as the Markdown parser of the OpenMinis port.

## SwiftMath

- https://github.com/mgriebling/SwiftMath, version 1.7.3 (pinned exactly)
- Copyright (c) 2023 Computer Inspirations. MIT License (the project's `LICENSE`)
- Bundles OpenType math fonts under their own licences, shipped beside them in
  `mathFonts.bundle`: the GUST Font License (`GUST-FONT-LICENSE.txt`, Latin
  Modern Math and TeX Gyre Termes Math) and the SIL Open Font License 1.1
  (`OFL.txt`, the others).
- Built into the iOS and macOS apps as a dependency of the OpenMinis port: it
  typesets LaTeX in Assistant replies on the device.

## TelemetryDeck Swift SDK

- https://github.com/TelemetryDeck/SwiftSDK, version 2.14.2
- Copyright (c) 2020 Daniel Jilg
- MIT License without the attribution clause (as stated in the project's
  LICENSE). Fetched by Swift Package Manager and linked by the official app
  targets; no copy is included here.
