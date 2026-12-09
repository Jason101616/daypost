# Footprint

Stays and trips for each logical day (04:00 to 04:00), parsed on device.

## Files

| Data | Where | Syncs |
| --- | --- | --- |
| Day record | `footprints/YYYY/MM/YYYY-MM-DD.footprint.json` in the journal root | Yes, with the journal |
| Place names | `location-names.json`, keys `fp:lat,lon` (looked up) and `fpu:lat,lon` (typed by the user) | Yes |
| Raw fixes | SQLite under Application Support, one per journal root | No |

Day files are **not** inside `entries/`: older releases report any unfamiliar JSON there as a damaged entry.

Deleting a day removes its raw fixes and leaves an empty file with `deletedAt`,
so photo backfill or another device cannot revive it. Importing a file or new
recording may fill it again.

When sources disagree: recorded > Google Timeline > GPX/KML > photos. A weaker
source never replaces a stronger day.

## Code

- `FootprintParser`: stay detection, trips, mode guess, 04:00 split. Pure.
- `FootprintStore`, `FootprintPointDatabase`, `FootprintImporter` in Core.
- `FootprintInsights` (replay position, lifetime totals, health and gaps,
  empty-day reasons, frequent-place snapping) and `FootprintExport` in Core.
- In the app: `FootprintView` (the tab: map and panel), `FootprintDayView`
  (replay, timeline, rename), `FootprintMapViews`, `FootprintOverviewView`,
  `FootprintSettingsView`, `FootprintBackfill`. The iPhone shell is
  `MobileShell`, `TodayView`, `FootprintJournalViews`, `AppOnboardingView`
  and `Motion`.

The parser is written for this project; no third-party code is included.

## App shell

- Five tabs on iPhone: Today, Journal, Trips (placeholder), Footprint, Me. The
  Mac keeps its layout and opens Footprint in a sheet.
- iPhone opens on the tab last used, otherwise Journal; the welcome pages end
  there too.
- Journal's Map view and "Location History" open Footprint with the Entries
  layer on.
- The Footprint tab dot is gold while recording, red when access needs fixing.
- UI tests start on Journal unless `LOCALJOURNAL_UI_TEST_INITIAL_TAB` is set,
  and see the welcome pages only with `LOCALJOURNAL_UI_TEST_ONBOARDING=1`.

## Home panel

- Ranges: Day, Week (last 7 days), Month and Year (calendar), All.
- Day shows distance by clock hour with height on its own scale, distance,
  steps and places; stays sit over the map. Point counts are shown only in
  Diagnostics.
- Steps come from `CMPedometer`, only with Motion & Fitness access and only for
  the week the sensor keeps. They are never estimated or saved.
- Heights are stored with new fixes in the local database (`alt` column); older
  fixes and imported days have none.
- The panel's Share opens the share poster below for what the panel shows.

## History that arrives by itself

- Apple Health workout routes (iOS, official target): anchored reads on launch,
  foreground and HealthKit background delivery. Kept in Application Support
  (`<database>.workouts.json`) and laid over days when read; never written to
  the synced day files, journal backups or AI drafts. Recorder, file and
  Timeline segments outrank them; they outrank lines between photos.
- A linked folder (security-scoped bookmark): new or changed CSV, GPX and KML
  files are imported with the `.automatic` origin, so deleted days stay deleted.
  A CSV layout with `dataTime`, `longitude` and `latitude` columns is
  understood; database backups are not.

## Live Activity (official iOS target)

`DaypostWidgets` (widget extension) draws the lock screen tiles and Dynamic
Island; the app words every value. The app starts it when in front, updates it
from the recorder at most every minute (3 minutes in background), and ends it
when recording is turned off.
Pause and Resume run in the app. iOS ends an activity after about 8 hours; it
starts again the next time Daypost is opened. Settings can turn it off.

## Inferred routes

Consecutive places with nothing recorded between them get an estimated route:
`MKDirections` (walking at 6 km/h or less over up to 5 km, otherwise driving),
one request per 1.5 s, or a great-circle arc over 300 km, above 250 km/h implied
or when there is no road. Cached on this device (`<database>.routes.json`),
drawn as the same unbroken line but lighter, replayed after real points, and
never added to recorded distance. Replay runs at one speed between stops, eased
only as it leaves and arrives.
This sends the two places' coordinates to Apple Maps. Transit is not requested.

## Atlas, layers and replay

- Overview is a row of cards swiped sideways, all time and then each year,
  newest first: distance, days, cities, countries and the four cities with most
  days, over a map of up to 40 dots that moves once a swipe settles. The cards
  (`FootprintOverviewSnapshot`) are built off the main thread, kept in memory and
  on this device, and shown from there at once. `FootprintRegionResolver` names
  new areas in the background, one per 1.5 s, saving in batches.
- Range maps have two layers: Explored Fog (a Canvas veil lifted along recorded
  routes and around places, not along estimates) and Heatmap (500 m cells by
  days spent, log scaled). No third-party code.
- Replay runs on a playback clock (`FootprintReplayTrack`): 20 to 30 s a day at
  1×, short pauses at places, moves smoothed and the whole day one unbroken
  line. `FootprintReplayDriver`
  ticks on the display link; `FootprintReplayMap` (MKMapView) moves the marker
  every frame and closes the camera with a damped step, at a steady zoom per
  segment. The map's accessibility value reports frames and slow frames.

## Map mode and style

The panel's map button hides the panel for a full map: Loc, Style, Search and
Info on the right, distance, places, time on the move and average and top speed at the lower
left, and Custom / Today / Yesterday with Overview along the bottom. Style sets
track colour, width, opacity, map style (including satellite and a 3D globe) and
the connect distance used when today and later days are built. Search sends the
typed text to Apple Maps.

## Onboarding and backfill

- Welcome pages (iOS 18+): value, location, photos, optional AI key. Anyone
  who recorded before, or answered earlier pages, skips them; Me can show them
  again. Recording starts, in Balanced, once location is granted and the user
  moves past that page.
- Modes are the engine's three details: Power saver (`placesOnly`), Balanced
  (`balanced`), High accuracy (`precise`). Their battery wording is an
  estimate and says so; replace it once measured.
- Photo backfill runs when the journal opens and when Photos changes, never
  prompts, and writes with the `.automatic` origin. Limited access always does
  a full pass. A day that would not change is left alone (compared in whole
  seconds, as saved); failed days are retried by themselves. Counts and timings
  are logged under subsystem `LocalJournal`, category `footprint`.
- Distance and time on the move come from recorded and imported routes only.
  Lines between photos are drawn but never summed.
- Totals read days through `summaryRecords()`: a per-device copy
  (`<database>.days.json`) that reopens only files whose size or date changed.
  It does not notice an iCloud conflict that leaves the file untouched.
- Night hours drop fixes and stop the live stream; the exit region stays armed.
- Frequent places are stored per device and applied while a day is rebuilt.
- A recording gap is reported when fixes jump 2 km with 30 minutes between
  them, or the app relaunches after dying mid-move. Pauses, off and night
  hours do not count.
- Export uses this device's fixes where present, otherwise the day file, with
  route times spread by distance.

## Overview and editing

- Overview (totals, top places, days per year) counts every saved day; cities and countries come from one reverse
  geocode per 0.05 degree cell, 1.5 s apart, cached on this device in
  `regions.json`. Three failures in a row stop the pass until "Try Again".
  A year summary is not built.
- Removing a trip or time range adds a `cuts` entry to the day file with the
  segments it touched, so rebuilds keep it removed and it can be restored on
  any device. Raw fixes stay in the local database; export skips them.
- Jumps are flagged only when the track leaps faster than 500 km/h and comes
  back, so flights are not flagged. Removed fixes are listed in
  `excludedSeconds`. Review needs this device's raw fixes.
- Older releases ignore both fields and drop them if they rewrite the day.
- Place names: area of interest (before iOS 26), then a point of interest
  within 60 m, a real name, the neighbourhood, and last the street without its
  house number. A home beside a shop can take the shop's name; renaming fixes
  it.

## Known limits

- Photo days use the device's current time zone; photos carry no reliable zone.
- Backups copy the whole journal root, day files included; the app asks iCloud
  for them all on launch. Raw fixes are not backed up by it, and the managed
  portable export does not include footprints.

## Background recording (iOS 18+)

`FootprintRecorderEngine` (Core, unit-tested) is the moving / sleeping cycle.
`FootprintRecorder` (iOS) feeds it from standard location updates with no
distance filter and no automatic pausing:

- Moving: blue indicator on. Balanced (10 m accuracy) saves a fix about every
  30 m at walking pace, spreading with speed (25 m + 3 s of travel, at most
  120 m; the distance filter follows, 20 to 80 m), High accuracy about every 12 m, Power saver (100 m accuracy
  and filter) about every 150 m.
- Sleeping, after 3 minutes without getting anywhere: standard updates stop, so
  the app may be suspended.
- Battery: backfills run only in front (route estimates for ranges only on
  power, once a day), today rebuilds at most every 15 s and only in front.
  Routine Live Activity updates come at most once a minute in front and every
  3 minutes in background; widgets every minute and every 15 minutes. Changes
  of state go at once. In background the iCloud journal is not watched.
  Diagnostics shows time per state and each job's cost.
- Visits, significant change and a 150 m `CLMonitor` exit region stay armed to
  relaunch the app if it is ended. `resumeAfterLaunch()` restarts everything
  from `LocalJournalApp.init`.
- Pause and night hours stop continuous updates; below 20% battery recording
  drops to Power saver.
- A rebuild from this device's fixes always replaces what it wrote before.
  While the app is open, today is rebuilt within about 5 s of a new saved fix;
  Diagnostics › Day build shows the last result.
- Poor fixes count as "still there" within 2.5 times their accuracy, and a
  route must get somewhere to count, so a phone on a desk adds no distance.
- Fixes more than 500 m apart are not joined into a route, so that stretch is
  neither drawn nor counted (Google Timeline imports keep Google's routes).

`CLLocationUpdate.liveUpdates` was tried first; wake events alone could not be
relied on to restart a stream in the background.

Recording is never switched on for someone who has not turned
it on. The recorder only writes fixes to the local database; day files are
rebuilt when the app is next open (at most the last 14 days). Mac shows
footprints and never records.

### Measuring on a device

Footprint settings › Diagnostics shows today's point count, the last point,
location access and what is being requested, then lists the trace (state changes,
about one line a minute while fixes arrive, battery level) and exports it. No
battery or gap figure has been measured yet. To measure: charge, unplug, record
a normal day, then read the longest moving gap and drain per hour (whole
device), and compare against a day with recording off.

Check on a real phone: Always prompt flow; wake after leaving a place with the
app suspended; wake after the system terminates the app and after reboot;
blue-indicator behaviour; pause expiry while closed; Approximate location;
Low Power Mode.

## Year in Footprint

Overview → Year Summary: one card per screen for a chosen year, from saved days
only (`FootprintYearSummary`).

- Distance is measured routes. Gaps, estimated legs and photo-to-photo lines add
  nothing.
- A city is new when no earlier year of the footprint has it. While areas are
  still unnamed the card says the counts may change.
- Home is a place marked or named "Home", else the spot slept at on three or
  more nights. Farthest-from-home and most-visited depend on it.
- An empty year shows one card saying so; partial years are labelled.

## Share posters

The panel's Share, day "•••" → Share Poster, the Overview share button, and the
year story's last card. Route, Photos (up to six) and Year styles, drawn at 1080×1920 with
`ImageRenderer`; the preview is the exported picture.

- "Hide home, work and sleep" (on by default) cuts routes within 500 m
  (`FootprintSharePrivacy`): marked frequent places, places named home or work,
  spots slept at on three or more nights, and the nights of the shared days and
  their neighbours, including where a shared day began in the morning. Places
  and photos inside are left out; a photo whose position is unknown is too.
- Turning place names off also drops the map, whose labels cannot be removed.
- Distances on the poster are the true totals.
