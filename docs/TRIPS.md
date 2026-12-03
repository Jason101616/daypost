# Trips

Plan a trip by hand or from a travel guide, then see it on a map day by day.

## Files

One readable file per trip, `trips/<id>.trip.json`, beside `entries/` and
`footprints/`, so trips follow the journal into iCloud Drive and backups.

- Writes are changes applied to the newest copy under a file coordinator.
- Conflict copies merge: the newer one wins; stops only the other has are kept
  unless either side removed them.
- Deleting leaves an empty marker with `deletedAt`.
- A file from a newer schema is listed as unreadable and never rewritten.

## Making a trip

- **New trip:** destination, length (dates optional, 30 days at most) and
  preferences, then plan with the user's own AI or by hand.
- **Import:** text, a link, or up to 6 screenshots. Booking screenshots become
  flight, train, ferry and stay stops, placed on their dates.
- **Review:** Select all, a count, "Added" for places the trip already holds,
  "Replace place"; then add to days, to the trip's **Ideas** list, or to
  **Saved places** (`trips/saved-places.json`).
- A trip holds 100 places. Deleting a day moves its places to Ideas.
- Trip files are schema 2; version 1 files open unchanged.

## The plan screen

The map with a sheet over it: Summary, one tab per day, **Ideas** (places with
no day) and **+**. Edit selects places to move, copy or delete (with Undo),
drag to reorder, or optimise a day (straight-line distance; at least three
places; the first place, booked journeys and the night's stay hold still).

Between stops a chip gives the way, distance and time. Its details compare
walking, cycling, driving and transit, set the trip's usual way and hand off to
Apple Maps, or Google Maps, Amap or Baidu Maps when installed. Under 200 m is
walked unless picked otherwise. Apple Maps gives no cycling route, so cycling
shows the straight-line distance, as does transit where no time is returned.

A trip may have no days at all. The interface calls `toPlan` "Ideas".

## Network

| Action | What leaves the device |
| --- | --- |
| Place search and suggestions | The typed or guide text for one place, to Apple |
| Directions | The two coordinates of a leg, to Apple; answers cached on this device |
| Opening a pasted link | A plain HTTPS request, no cookies, no sign-in, nothing cached |
| Planning a new trip with AI | Destination, number of days, chosen preferences and the language, to the user's own AI provider, after its own consent |
| Picking places out of a guide | The guide's text, the destination city and the language, to the user's own AI provider, after a one-time consent that shows the exact text |

Screenshots are read with Vision on the device; the pictures are never sent.
Without an AI key, the user trims the text to one place per line and Apple Maps
matches those names.

## Plan against actual

From a trip's first date, its footprint days are read (never written):

- a stop is visited when a stay is within 150 m on any trip day up to today;
- its day passing without one makes it skipped;
- stays near no planned stop are listed once per spot, with "Add to trip";
- Today shows a card while a trip is under way.

Hidden when "Show map and location labels" is off.

## Code

- Core: `TripModels`, `TripActuals`, `TripRoutePlanning` (legs, optimiser), `TripStore`, `TripExtraction` (request, schema, parser,
  typed lists), `TripPlaceMatcher`, `TripLinkReader`.
- App: `TripsView`, `TripDetailView`, `TripEditors`, `TripImportView` and
  `TripImportModel`, `TripServices` (search, directions, reachability, UI-test
  stubs), `TripLibrary`, `TripComponents`.

## Not yet

A share extension (needs a new target and an App Group), clipboard detection,
Pages that need JavaScript (no hidden web view), pictures inside a linked page,
weather, AI re-planning and sharing.

## Privacy

Link fetching, map search and the AI import send data off the device (see
**Network**); a privacy policy for any build has to cover them.
