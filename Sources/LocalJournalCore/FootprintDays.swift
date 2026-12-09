import Foundation

// MARK: A day as shown

extension FootprintDay {
    /// The longest silence after which the same place on both sides still
    /// reads as one unbroken night there.
    private static let longestQuietNight: TimeInterval = 18 * 3600
    /// The two saved halves of one stay can be placed this far apart.
    private static let splitHalvesReach = 500.0
    private static let smallestPiece: TimeInterval = 60

    /// Midnight to midnight of `date`, put together from the day files on both
    /// sides of its midnight (each runs 04:00 to 04:00). A stay across
    /// midnight is on both days, ending at 24:00 on one and starting at 00:00
    /// on the other. For showing only; never save the result.
    ///
    /// A still phone may report nothing for hours, so the same place on both
    /// sides of a quiet night joins up. Without something in a neighbouring
    /// record saying the person was there, nothing is filled in.
    public static func shown(
        _ date: String, previous: FootprintDay?, own: FootprintDay?, next: FootprintDay?, now: Date = Date()
    ) -> FootprintDay? {
        let marker = own?.deletedAt == nil ? nil : own
        let before = previous?.deletedAt == nil ? previous : nil
        let record = own?.deletedAt == nil ? own : nil
        guard let zoneID = (record ?? before)?.timeZone, let zone = TimeZone(identifier: zoneID),
              let interval = FootprintCalendar.interval(ofDay: date, in: zone) else { return marker }
        let sources = [before, record].compactMap { $0 }
        let trips = sources.flatMap(\.trips).sorted { $0.start < $1.start }
        let removed = sources.flatMap(\.removedStayIDs)

        var stays = (before?.stays ?? []).sorted { $0.arrival < $1.arrival }
        var later = (record?.stays ?? []).sorted { $0.arrival < $1.arrival }
        if let earlier = stays.last, let opening = later.first,
           !trips.contains(where: { $0.start >= earlier.arrival && $0.start < opening.arrival }) {
            let isSplit = earlier.continuesToNextDay && opening.continuesFromPreviousDay
                && opening.arrival.timeIntervalSince(earlier.departure) <= smallestPiece
                && earlier.center.distance(to: opening.center) <= splitHalvesReach
            let isQuiet = removed.isEmpty && isSameNight(earlier, opening)
                && !isCut(from: earlier.departure, to: opening.arrival, in: sources)
            if isSplit || isQuiet {
                var whole = earlier
                whole.departure = max(earlier.departure, opening.departure)
                whole.continuesToNextDay = opening.continuesToNextDay
                whole.photoCount += opening.photoCount
                whole.pointCount += opening.pointCount
                // The half with more fixes knows better where it was.
                if opening.pointCount > earlier.pointCount {
                    whole.center = opening.center
                    whole.radius = opening.radius
                    whole.sourceName = opening.sourceName
                }
                if earlier.arrival < interval.start { whole.id = opening.id }
                stays[stays.count - 1] = whole
                later.removeFirst()
            }
        }
        stays = (stays + later).sorted { $0.arrival < $1.arrival }.compactMap { clip($0, to: interval) }

        let dayTrips = trips.filter { interval.start <= $0.start && $0.start < interval.end }
        // The night that goes on is only known from the record after.
        if now >= interval.end, removed.isEmpty, next?.removedStayIDs.isEmpty != false,
           let last = stays.last, last.departure < interval.end,
           !trips.contains(where: { $0.start >= last.arrival }),
           let opening = next?.openingStay, isSameNight(last, opening),
           !isCut(from: last.departure, to: interval.end, in: sources + [next].compactMap { $0 }) {
            stays[stays.count - 1].departure = interval.end
            stays[stays.count - 1].continuesToNextDay = true
        }

        if stays.isEmpty, dayTrips.isEmpty {
            if record == nil { return marker }
            // Deleted, though its file lives on for the next day's small hours.
            if sources.contains(where: { $0.cuts?.contains { $0.isDeletion(of: interval) } == true }) {
                return FootprintDay(date: date, timeZone: zoneID, updatedAt: now, deletedAt: now)
            }
        }
        var day = FootprintDay(
            date: date, timeZone: zoneID, updatedAt: sources.map(\.updatedAt).max() ?? now,
            stays: stays, trips: dayTrips, removedStayIDs: record?.removedStayIDs ?? []
        )
        day.parser = (record ?? before)?.parser ?? FootprintDay.parserVersion
        let cuts = sources.flatMap { $0.cuts ?? [] }.filter { $0.start < interval.end && $0.end > interval.start }
        day.cuts = cuts.isEmpty ? nil : cuts
        let seconds = sources.flatMap { $0.excludedSeconds ?? [] }.filter {
            let time = Date(timeIntervalSince1970: Double($0))
            return interval.start <= time && time < interval.end
        }
        day.excludedSeconds = seconds.isEmpty ? nil : Set(seconds).sorted()
        day.uncalibratedStayIDs = record?.uncalibratedStayIDs
        day.clearedBefore = record?.clearedBefore
        return day.tidied()
    }

    private static func clip(_ stay: FootprintStay, to day: DateInterval) -> FootprintStay? {
        let isMoment = stay.departure == stay.arrival
        guard isMoment ? day.start <= stay.arrival && stay.arrival < day.end
                : stay.arrival < day.end && stay.departure > day.start else { return nil }
        var piece = stay
        if stay.arrival < day.start {
            piece.arrival = day.start
            piece.unadjustedArrival = nil
            piece.continuesFromPreviousDay = true
        }
        if stay.departure > day.end {
            piece.departure = day.end
            piece.continuesToNextDay = true
        }
        // A sliver left beside midnight is not a place on this day.
        let isTrimmed = piece.arrival != stay.arrival || piece.departure != stay.departure
        return isTrimmed && piece.duration < smallestPiece ? nil : piece
    }

    private var openingStay: FootprintStay? {
        guard deletedAt == nil, let stay = stays.min(by: { $0.arrival < $1.arrival }),
              !trips.contains(where: { $0.start < stay.arrival }) else { return nil }
        return stay
    }

    private static func isSameNight(_ earlier: FootprintStay, _ later: FootprintStay) -> Bool {
        earlier.source != .photo && later.source != .photo
            && earlier.center.distance(to: later.center) <= FootprintParser.Configuration().mergeDistance
            && later.arrival.timeIntervalSince(earlier.departure) <= longestQuietNight
    }

    private static func isCut(from: Date, to: Date, in days: [FootprintDay]) -> Bool {
        days.contains { $0.cuts?.contains { $0.start < to && $0.end > from } == true }
    }

    /// The days whose midnight-to-midnight view has something from this
    /// record; its own date when it holds nothing.
    func shownDates() -> [String] {
        guard let zone = TimeZone(identifier: timeZone) else { return [date] }
        let moments = stays.flatMap { [$0.arrival, max($0.arrival, $0.departure.addingTimeInterval(-1))] }
            + trips.map(\.start)
        let dates = Set(moments.map { FootprintCalendar.dayString(for: $0, in: zone) })
        return dates.isEmpty ? [date] : dates.sorted()
    }
}

private extension FootprintCut {
    /// What deleting a day leaves behind: closed hours holding nothing.
    func isDeletion(of day: DateInterval) -> Bool {
        stays.isEmpty && trips.isEmpty && start <= day.start && end > day.start
    }
}

// MARK: Reading days

extension FootprintStore {
    /// The saved record with this device's workout routes laid over it.
    private func laid(_ date: String, workouts days: [String: FootprintDay]) throws -> FootprintDay? {
        FootprintDay.laying(days[date], over: try record(date))
    }

    /// The day to show, midnight to midnight; a deletion marker when that is
    /// all there is. Never save what this returns.
    public func shownRecord(_ date: String, now: Date = Date()) throws -> FootprintDay? {
        let routes = workouts.days()
        // A neighbour that cannot be read yet simply adds nothing.
        func neighbour(_ offset: Int) -> FootprintDay? {
            FootprintCalendar.day(date, offsetBy: offset).flatMap { (try? laid($0, workouts: routes)) ?? nil }
        }
        return FootprintDay.shown(
            date, previous: neighbour(-1), own: try laid(date, workouts: routes), next: neighbour(1), now: now
        )
    }

    /// Nil when there is no day or the user deleted it. Throws when its file
    /// exists but cannot be read yet.
    public func day(_ date: String, now: Date = Date()) throws -> FootprintDay? {
        let day = try shownRecord(date, now: now)
        return day?.deletedAt == nil ? day : nil
    }

    private func records() -> [String: FootprintDay] {
        var records = summaryRecords()
        for (date, workout) in workouts.days() {
            records[date] = FootprintDay.laying(workout, over: records[date])
        }
        return records
    }

    /// Every date with something to show or a day file, oldest first.
    public func dayDates() -> [String] {
        Set(recordDates()).union(records().values.flatMap { $0.shownDates() }).sorted()
    }

    /// The readable, not deleted days, oldest first.
    public func summaryDays(now: Date = Date()) -> [FootprintDay] {
        let records = records()
        return Set(records.values.flatMap { $0.shownDates() }).sorted().compactMap { date in
            func neighbour(_ offset: Int) -> FootprintDay? {
                FootprintCalendar.day(date, offsetBy: offset).flatMap { records[$0] }
            }
            let day = FootprintDay.shown(
                date, previous: neighbour(-1), own: records[date], next: neighbour(1), now: now
            )
            return day?.deletedAt == nil ? day : nil
        }
    }
}

// MARK: Editing a shown day

/// A shown day comes from its own file and the one before (00:00 to 04:00 is
/// saved with the evening), so a change has to reach whichever holds it.
extension FootprintStore {
    private func files(of date: String) -> [String] {
        [FootprintCalendar.day(date, offsetBy: -1), date].compactMap { $0 }
    }

    private func saved(_ date: String) -> FootprintDay? {
        let record = (try? record(date)) ?? nil
        return record?.deletedAt == nil ? record : nil
    }

    @discardableResult
    private func edit(_ date: String, _ change: (inout FootprintDay) -> Void) throws -> FootprintDay? {
        var result: FootprintDay?
        let workout = workouts.days()[date]
        try update(date: date) { existing in
            // A day known only from workouts still takes a removal.
            let blank = workout.map { FootprintDay(date: date, timeZone: $0.timeZone) }
            guard var day = existing ?? blank, day.deletedAt == nil else { return nil }
            change(&day)
            result = day
            return day
        }
        return result
    }

    @discardableResult
    public func removeStay(_ stayID: String, fromDay date: String, now: Date = Date()) throws -> FootprintDay? {
        let stay = try day(date, now: now)?.stays.first { $0.id == stayID }
        let whole = files(of: date).first { file in
            saved(file)?.stays.contains {
                $0.id == stayID && (stay == nil || ($0.arrival == stay?.arrival && $0.departure == stay?.departure))
            } == true
        }
        if let whole {
            try edit(whole) { $0.removeStay(id: stayID, at: now) }
        } else if let stay {
            // Part of a longer stay: only the part on this day goes.
            return try cut(from: stay.arrival, to: stay.departure, day: date, now: now)
        }
        return try self.day(date, now: now)
    }

    @discardableResult
    public func undoArrivalAdjustment(stayID: String, day date: String, now: Date = Date()) throws -> FootprintDay? {
        for file in files(of: date) where saved(file)?.stays.contains(where: { $0.id == stayID }) == true {
            try edit(file) { day in
                day.uncalibratedStayIDs = Array(Set((day.uncalibratedStayIDs ?? []) + [stayID])).sorted()
                day.applyArrivalOverrides()
                day.updatedAt = now
            }
        }
        return try day(date, now: now)
    }

    @discardableResult
    public func setTripMode(
        _ mode: FootprintTransportMode, tripID: String, day date: String, now: Date = Date()
    ) throws -> FootprintDay? {
        for file in files(of: date) where saved(file)?.trips.contains(where: { $0.id == tripID }) == true {
            try edit(file) { day in
                guard let index = day.trips.firstIndex(where: { $0.id == tripID }) else { return }
                day.trips[index].mode = mode
                day.trips[index].confidence = 1
                day.updatedAt = now
            }
        }
        return try day(date, now: now)
    }

    /// Removes a stretch of the day, such as one trip. Reversible.
    @discardableResult
    public func cut(from: Date, to: Date, day date: String, now: Date = Date()) throws -> FootprintDay? {
        var targets = files(of: date).filter { file in
            guard let record = saved(file) else { return false }
            return record.stays.contains { $0.arrival < to && $0.departure > from }
                || record.trips.contains { $0.start < to && $0.end > from }
        }
        if targets.isEmpty { targets = [date] }
        // One id, so that putting it back reaches every file it touched.
        let id = UUID().uuidString
        for file in targets {
            try edit(file) { $0.cut(from: from, to: to, at: now, id: id) }
        }
        return try day(date, now: now)
    }

    /// Puts back the latest cut, or with `all` every cut touching the day.
    @discardableResult
    public func restoreCuts(day date: String, all: Bool, now: Date = Date()) throws -> FootprintDay? {
        guard let zoneID = (saved(date) ?? files(of: date).compactMap(saved).first)?.timeZone,
              let zone = TimeZone(identifier: zoneID),
              let interval = FootprintCalendar.interval(ofDay: date, in: zone) else { return nil }
        // The latest cut of the day sits last in the file changed last.
        let latest = files(of: date).compactMap(saved)
            .filter { $0.cuts?.last.map { $0.end > interval.start && $0.start < interval.end } == true }
            .max { $0.updatedAt < $1.updatedAt }?.cuts?.last?.id
        for file in files(of: date) {
            try edit(file) { day in
                while let last = day.cuts?.last,
                      all ? file == date || (last.end > interval.start && last.start < interval.end)
                          : last.id == latest {
                    day.restoreCuts(all: false, at: now)
                    if !all { break }
                }
            }
        }
        return try day(date, now: now)
    }

    /// Records fixes as removed (or no longer removed). The day still has to
    /// be rebuilt from this device's fixes to show it.
    @discardableResult
    public func setExcluded(
        _ times: [Date], excluded: Bool, day date: String, now: Date = Date()
    ) throws -> FootprintDay? {
        let zone = (saved(date) ?? files(of: date).compactMap(saved).first)
            .flatMap { TimeZone(identifier: $0.timeZone) } ?? .current
        let byFile = Dictionary(grouping: times) { FootprintCalendar.recordDayString(for: $0, in: zone) }
        for (file, times) in byFile {
            try edit(file) { day in
                var seconds = Set(day.excludedSeconds ?? [])
                if excluded {
                    seconds.formUnion(times.map(FootprintDay.second))
                } else {
                    seconds.subtract(times.map(FootprintDay.second))
                }
                day.excludedSeconds = seconds.isEmpty ? nil : seconds.sorted()
                day.updatedAt = now
            }
        }
        return try day(date, now: now)
    }

    /// Forgets every removal, so a rebuild shows the day as it was.
    @discardableResult
    public func restoreAll(day date: String, now: Date = Date()) throws -> FootprintDay? {
        try restoreCuts(day: date, all: true, now: now)
        for file in files(of: date) {
            try edit(file) { day in
                guard day.excludedSeconds != nil else { return }
                day.excludedSeconds = nil
                day.updatedAt = now
            }
        }
        return try day(date, now: now)
    }

    /// Deletes midnight to midnight for good. What the same files hold of the
    /// neighbouring days stays, and the hours deleted are closed to rebuilds.
    public func deleteDay(_ date: String, timeZone: TimeZone, now: Date = Date()) throws {
        let zone = saved(date).flatMap { TimeZone(identifier: $0.timeZone) } ?? timeZone
        guard let interval = FootprintCalendar.interval(ofDay: date, in: zone) else {
            throw FootprintStoreError.invalidDate
        }
        // Up to now only: deleting today must not stop it recording.
        let closed = FootprintCut(
            id: UUID().uuidString, start: interval.start,
            end: max(interval.start, min(interval.end, now)), stays: [], trips: []
        )
        func close(_ day: inout FootprintDay) {
            // Earlier removals inside these hours must not keep copies.
            day.cuts = (day.cuts ?? []).filter { $0.start < interval.start || $0.end > interval.end } + [closed]
            day.updatedAt = now
        }
        if let file = FootprintCalendar.day(date, offsetBy: -1), let record = saved(file),
           record.stays.contains(where: { $0.departure > interval.start })
            || record.trips.contains(where: { $0.start >= interval.start }) {
            try edit(file) { day in
                day.stays = day.stays.compactMap { stay in
                    guard stay.departure > interval.start else { return stay }
                    guard stay.arrival < interval.start else { return nil }
                    var kept = stay
                    kept.departure = interval.start
                    kept.continuesToNextDay = false
                    return kept
                }
                day.trips.removeAll { $0.start >= interval.start }
                close(&day)
            }
        }
        // This date's own file also holds the next day's small hours.
        try update(date: date) { existing in
            var day = existing ?? FootprintDay(date: date, timeZone: zone.identifier)
            day.stays = day.stays.compactMap { stay in
                guard stay.departure > interval.end else { return nil }
                var kept = stay
                kept.arrival = max(stay.arrival, interval.end)
                return kept
            }
            day.trips.removeAll { $0.start < interval.end }
            guard day.deletedAt == nil, !day.isEmpty else {
                return FootprintDay(date: date, timeZone: zone.identifier, updatedAt: now, deletedAt: now)
            }
            close(&day)
            return day
        }
    }
}
