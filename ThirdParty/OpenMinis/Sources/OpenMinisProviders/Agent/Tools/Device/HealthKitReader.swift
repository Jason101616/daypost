// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/HealthKitOffload.m
//
// HealthKit behind HealthTools.swift, iPhone only, following upstream's read
// handlers: daily statistics collections for cumulative types, newest-first
// samples for the rest, upstream's sleep stage names and workout fields.
// [Daypost] Read only; authorization asks for exactly the types of the call.
#if os(iOS) && canImport(HealthKit)
import Foundation
import HealthKit

public final class HealthKitReader: HealthReader, @unchecked Sendable {
    private let store = HKHealthStore()

    public init() {}

    public var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private static func quantity(_ name: String) -> (HKQuantityTypeIdentifier, HKUnit, Double)? {
        // (identifier, unit, multiplier for the output)
        switch name {
        case "steps": (.stepCount, .count(), 1)
        case "distance": (.distanceWalkingRunning, .meterUnit(with: .kilo), 1)
        case "active-energy": (.activeEnergyBurned, .kilocalorie(), 1)
        case "basal-energy": (.basalEnergyBurned, .kilocalorie(), 1)
        case "flights-climbed": (.flightsClimbed, .count(), 1)
        case "exercise-time": (.appleExerciseTime, .minute(), 1)
        case "calories": (.dietaryEnergyConsumed, .kilocalorie(), 1)
        case "protein": (.dietaryProtein, .gram(), 1)
        case "carbs": (.dietaryCarbohydrates, .gram(), 1)
        case "fat": (.dietaryFatTotal, .gram(), 1)
        case "water": (.dietaryWater, .literUnit(with: .milli), 1)
        case "caffeine": (.dietaryCaffeine, .gramUnit(with: .milli), 1)
        case "heart-rate": (.heartRate, HKUnit.count().unitDivided(by: .minute()), 1)
        case "resting-heart-rate": (.restingHeartRate, HKUnit.count().unitDivided(by: .minute()), 1)
        case "walking-heart-rate": (.walkingHeartRateAverage, HKUnit.count().unitDivided(by: .minute()), 1)
        case "hrv": (.heartRateVariabilitySDNN, .secondUnit(with: .milli), 1)
        case "vo2-max": (.vo2Max, HKUnit.literUnit(with: .milli).unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute())), 1)
        case "blood-oxygen": (.oxygenSaturation, .percent(), 100)
        case "respiratory-rate": (.respiratoryRate, HKUnit.count().unitDivided(by: .minute()), 1)
        case "body-temperature": (.bodyTemperature, .degreeCelsius(), 1)
        case "blood-glucose": (.bloodGlucose, HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)), 1)
        case "weight": (.bodyMass, .gramUnit(with: .kilo), 1)
        case "body-fat": (.bodyFatPercentage, .percent(), 100)
        case "bmi": (.bodyMassIndex, .count(), 1)
        case "walking-speed": (.walkingSpeed, HKUnit.meterUnit(with: .kilo).unitDivided(by: .hour()), 1)
        default: nil
        }
    }

    /// Only the types this call reads.
    private static func types(_ metric: HealthMetric) -> Set<HKObjectType> {
        switch metric.kind {
        case .cumulative, .discrete:
            return Self.quantity(metric.name).map { [HKQuantityType($0.0)] } ?? []
        case .sleep: return [HKCategoryType(.sleepAnalysis)]
        case .workouts: return [HKObjectType.workoutType(), HKQuantityType(.activeEnergyBurned), HKQuantityType(.distanceWalkingRunning)]
        case .bloodPressure:
            return [HKQuantityType(.bloodPressureSystolic), HKQuantityType(.bloodPressureDiastolic)]
        case .summary: return [HKObjectType.activitySummaryType()]
        }
    }

    public func requestRead(_ metrics: [HealthMetric]) async -> Bool {
        guard isAvailable else { return false }
        let read = metrics.reduce(into: Set<HKObjectType>()) { $0.formUnion(Self.types($1)) }
        do {
            try await store.requestAuthorization(toShare: [], read: read)
            return true
        } catch {
            return false
        }
    }

    private static let iso = ISO8601DateFormatter()
    private static func date(_ date: Date) -> String { iso.string(from: date) }
    private static func round(_ value: Double, _ places: Double = 100) -> Double { (value * places).rounded() / places }

    private static func source(_ sample: HKSample) -> String { sample.sourceRevision.source.name }

    public func read(_ metric: HealthMetric, start: Date, end: Date, limit: Int) async throws -> HealthResult {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        switch metric.kind {
        case .cumulative:
            guard let (identifier, unit, scale) = Self.quantity(metric.name) else { return HealthResult([:]) }
            let calendar = Calendar.current
            let descriptor = HKStatisticsCollectionQueryDescriptor(
                predicate: .quantitySample(type: HKQuantityType(identifier), predicate: predicate),
                options: .cumulativeSum, anchorDate: calendar.startOfDay(for: start), intervalComponents: DateComponents(day: 1)
            )
            let collection = try await descriptor.result(for: store)
            var days: [[String: Any]] = []
            var total = 0.0
            collection.enumerateStatistics(from: start, to: end) { statistics, _ in
                let value = (statistics.sumQuantity()?.doubleValue(for: unit) ?? 0) * scale
                total += value
                days.append(["date": Self.date(statistics.startDate), "value": Self.round(value)])
            }
            return HealthResult(["days": days, "total": Self.round(total), "unit": metric.unit])
        case .discrete:
            guard let (identifier, unit, scale) = Self.quantity(metric.name) else { return HealthResult([:]) }
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(identifier), predicate: predicate)],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: limit + 1
            )
            let samples = try await descriptor.result(for: store)
            var result: [String: Any] = [
                "samples": samples.prefix(limit).map {
                    ["date": Self.date($0.startDate), "value": Self.round($0.quantity.doubleValue(for: unit) * scale), "source": Self.source($0)]
                },
                "count": min(samples.count, limit), "unit": metric.unit,
            ]
            if samples.count > limit { result["_warning"] = "Showing the newest \(limit); more exist. Narrow the range or raise limit." }
            return HealthResult(result)
        case .sleep:
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: limit
            )
            let samples = try await descriptor.result(for: store)
            return HealthResult(["samples": samples.map { sample -> [String: Any] in
                let value: String = switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
                case .inBed: "inBed"
                case .asleepCore: "asleepCore"
                case .asleepDeep: "asleepDeep"
                case .asleepREM: "asleepREM"
                case .awake: "awake"
                default: "asleep"
                }
                return ["start": Self.date(sample.startDate), "end": Self.date(sample.endDate), "value": value, "source": Self.source(sample),
                        "duration_hours": Self.round(sample.endDate.timeIntervalSince(sample.startDate) / 3600)]
            }, "count": samples.count])
        case .workouts:
            let descriptor = HKSampleQueryDescriptor(
                predicates: [.workout(predicate)], sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: limit
            )
            let workouts = try await descriptor.result(for: store)
            return HealthResult(["workouts": workouts.map { workout -> [String: Any] in
                let energy = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0
                let distance = workout.totalDistance?.doubleValue(for: .meterUnit(with: .kilo)) ?? 0
                var item: [String: Any] = [
                    "start": Self.date(workout.startDate), "end": Self.date(workout.endDate),
                    "type": Self.workoutName(workout.workoutActivityType),
                    "duration_minutes": Self.round(workout.duration / 60, 10), "calories": energy.rounded(),
                    "distance_km": Self.round(distance), "source": Self.source(workout),
                ]
                if let indoor = workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool { item["indoor"] = indoor }
                if distance > 0, workout.duration > 0 { item["avg_speed_kmh"] = Self.round(distance / (workout.duration / 3600)) }
                return item
            }, "count": workouts.count])
        case .bloodPressure:
            let unit = HKUnit.millimeterOfMercury()
            async let systolic = HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.bloodPressureSystolic), predicate: predicate)],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: limit
            ).result(for: store)
            async let diastolic = HKSampleQueryDescriptor(
                predicates: [.quantitySample(type: HKQuantityType(.bloodPressureDiastolic), predicate: predicate)],
                sortDescriptors: [SortDescriptor(\.startDate, order: .reverse)], limit: limit
            ).result(for: store)
            let lows = try await diastolic
            let readings: [[String: Any]] = try await systolic.map { high in
                var row: [String: Any] = ["date": Self.date(high.startDate), "systolic": high.quantity.doubleValue(for: unit).rounded(), "source": Self.source(high)]
                if let low = lows.first(where: { abs($0.startDate.timeIntervalSince(high.startDate)) < 1 }) {
                    row["diastolic"] = low.quantity.doubleValue(for: unit).rounded()
                }
                return row
            }
            return HealthResult(["samples": readings, "count": readings.count, "unit": "mmHg"])
        case .summary:
            let calendar = Calendar.current
            var from = calendar.dateComponents([.year, .month, .day, .era], from: start)
            var to = calendar.dateComponents([.year, .month, .day, .era], from: end)
            from.calendar = calendar
            to.calendar = calendar
            let summaries = try await HKActivitySummaryQueryDescriptor(predicate: HKQuery.predicate(forActivitySummariesBetweenStart: from, end: to))
                .result(for: store)
            return HealthResult(["days": summaries.map { summary -> [String: Any] in
                let day = summary.dateComponents(for: calendar).date.map(Self.date) ?? ""
                return [
                    "date": day,
                    "move_kcal": summary.activeEnergyBurned.doubleValue(for: .kilocalorie()).rounded(),
                    "move_goal_kcal": summary.activeEnergyBurnedGoal.doubleValue(for: .kilocalorie()).rounded(),
                    "exercise_min": summary.appleExerciseTime.doubleValue(for: .minute()).rounded(),
                    "exercise_goal_min": summary.appleExerciseTimeGoal.doubleValue(for: .minute()).rounded(),
                    "stand_hours": summary.appleStandHours.doubleValue(for: .count()).rounded(),
                    "stand_goal_hours": summary.appleStandHoursGoal.doubleValue(for: .count()).rounded(),
                ]
            }, "count": summaries.count])
        }
    }

    private static func workoutName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .walking: "walking"
        case .running: "running"
        case .cycling: "cycling"
        case .hiking: "hiking"
        case .swimming: "swimming"
        case .yoga: "yoga"
        case .functionalStrengthTraining: "functional_strength"
        case .traditionalStrengthTraining: "strength"
        case .highIntensityIntervalTraining: "hiit"
        case .elliptical: "elliptical"
        case .rowing: "rowing"
        case .dance: "dance"
        case .pilates: "pilates"
        case .coreTraining: "core"
        case .mindAndBody: "mind_and_body"
        case .stairClimbing: "stair_climbing"
        case .tennis: "tennis"
        case .soccer: "soccer"
        case .basketball: "basketball"
        case .downhillSkiing: "downhill_skiing"
        case .snowboarding: "snowboarding"
        default: "other_\(type.rawValue)"
        }
    }
}
#endif
