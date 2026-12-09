# Analytics events

Daypost sends anonymous usage counts so its makers can see where people get
stuck. It is on unless you turn it off in Me › Privacy › Share anonymous usage
stats. This page lists every event. `AnalyticsTests` fails if the table and
`Sources/LocalJournalCore/AnalyticsEvents.swift` disagree.

## Never sent

Entry text or titles, photos, coordinates, routes, place or trip names, AI
prompts or replies, API keys, model names, file names, error messages. Event
payloads are closed Swift enums, so there is no case that could hold any of
them. No IDFA, no IDFV, no account, no email.

## What travels with an event

- A random install ID created by Daypost. Reset it in Me › Privacy › Reset
  analytics ID; switching sharing off deletes it. The TelemetryDeck SDK hashes
  it on the device before sending.
- What the TelemetryDeck SDK adds itself: app version and build, operating
  system and version, device model, screen size and orientation, language,
  region and time zone, the hour, day and week, appearance and accessibility
  settings (such as text size, bold text, reduce motion), whether it is a
  simulator, TestFlight or App Store copy, a session ID, and SDK retention
  fields (left empty because the SDK's own session statistics are off).
  TelemetryDeck's documentation is the full list.

## Levels

| Level | Meaning |
| --- | --- |
| L0 | Never leaves the device. |
| L1 | Anonymous usage counts. The only level that is granted. |
| L2 | Personalisation. Reserved; not granted, no event uses it. |
| L3 | Ads. Reserved; not implemented. |

## Events

| Event | Level | Parameters |
| --- | --- | --- |
| `onboarding_viewed` | L1 | none |
| `onboarding_step_completed` | L1 | `step`: welcome, location, photos, ai |
| `onboarding_finished` | L1 | none |
| `onboarding_skipped` | L1 | `step`: welcome, location, photos, ai |
| `permission_result` | L1 | `kind`: location, precise, always, photos, health, motion, notifications; `result`: granted, denied, limited, requested |
| `tab_viewed` | L1 | `tab`: entry, today, journals, trips, footprint, me |
| `entry_created` | L1 | `source`: manual, ai_draft |
| `entry_edited` | L1 | `source`: manual, ai_draft |
| `ai_setup_step` | L1 | `step`: provider_selected, key_saved, key_test_passed, key_test_failed, consent_shown, consent_agreed |
| `ai_draft_requested` | L1 | none |
| `ai_draft_succeeded` | L1 | none |
| `ai_draft_failed` | L1 | `error_class`: no_data, missing_key, invalid_key, invalid_address, model_unavailable, rate_limited, quota_exhausted, provider_unavailable, network, rejected, refused, empty_response, other |
| `footprint_day_opened` | L1 | none |
| `footprint_replay_played` | L1 | none |
| `footprint_overview_opened` | L1 | none |
| `footprint_place_renamed` | L1 | none |
| `footprint_share_tapped` | L1 | none |
| `trip_created` | L1 | none |
| `trip_import_started` | L1 | `kind`: link, text, screenshot |
| `trip_import_succeeded` | L1 | `kind`: link, text, screenshot |
| `trip_import_failed` | L1 | `reason_class`: not_a_link, link_blocked, link_has_no_text, offline, no_text, no_places, unreadable_reply, ai, other |
| `trip_stop_added` | L1 | none |
| `assistant_opened` | L1 | `source`: today, entry, trip, me |
| `assistant_turn` | L1 | `outcome`: answered, failed, stopped |
| `assistant_tool` | L1 | `data`: basics, journal, footprint, trips, photos, calendar, web, email, mcp, memory, device (Weather, Home, NFC, Alarms; which one is not sent); `outcome`: done, failed, declined, cancelled |
| `widget_added` | L1 | none |
| `live_activity_started` | L1 | none |
| `app_opened` | L1 | `day_index`: d0, d1, d2_7, d8_30, d31_plus |
| `session_ended` | L1 | `length`: lt_10s, 10s_1m, 1m_5m, 5m_30m, gt_30m |

## When they fire

- Nothing is sent while a new user is still in the welcome pages: events are
  held on the device until the last page, which shows the switch. Switching it
  off there discards them. Closing the app before then loses them.
- `onboarding_skipped` is "Not now" on a page, or finishing without a key.
- `permission_result` reports an answer given while Daypost could see the
  question, or a later change. `notifications` is reserved: Daypost does not ask
  for them. Health never says what was chosen, so it reports `requested`.
- `entry_created` with `ai_draft` means a draft was added to an entry that had
  no text yet; added to an entry with text it is `entry_edited` with `ai_draft`.
  `entry_edited` with `manual` means the editor's text changed, including by
  adding a draft, at most once between two app opens.
- `tab_viewed` and the welcome pages are iPhone only. On the Mac a session lasts
  until the app is hidden or quits.
- `assistant_tool` names the kind of data a tool used and how it ended
  (`declined` when the user said no). Never the question, the reply, the tool's
  arguments or what it read.
- `widget_added` is sent once per install, the first time a home or lock screen
  widget is found.
- `app_opened` counts days from the first launch that had analytics, so an
  install that predates it starts again at `d0`.

## Building without it

The sender is compiled only into the shipping app targets and only when
`Config/Analytics.xcconfig` (untracked) exists. Copy
`Config/Analytics.example.xcconfig` to that name and put your own TelemetryDeck
app ID in it. Without the file, or with an empty ID, nothing is sent. The
TelemetryDeck package is still downloaded and linked.
