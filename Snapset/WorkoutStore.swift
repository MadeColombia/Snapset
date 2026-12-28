import Foundation
import SwiftData

/// What the workout screen needs from storage. SwiftData today; a different database only replaces the implementation.
@MainActor
protocol WorkoutStore {
    func save()
    func exercise(id: String) -> Exercise?
    func add(_ set: SetEntry, to session: WorkoutSession)
    func delete(_ set: SetEntry, from session: WorkoutSession)
    /// One exercise's past sets grouped by session, newest first, leaving out `current`.
    func history(of exerciseID: String, excluding current: WorkoutSession?) -> [[Progression.LoggedSet]]
    func isNewBest(_ set: SetEntry, in session: WorkoutSession) -> Bool
    /// Ends the workout; false when it was thrown away (no sets) or already finished.
    func finish(_ session: WorkoutSession) -> Bool
    func summary(of session: WorkoutSession, nextKg: [String: Double], targetRestSeconds: TimeInterval) -> WorkoutSummary
    /// Keeps the Live Activity, reminders and live Health session in step with `session`.
    func syncActivity(_ session: WorkoutSession)
}

struct SwiftDataWorkoutStore: WorkoutStore {
    let context: ModelContext

    func save() { try? context.save() }

    func exercise(id: String) -> Exercise? {
        try? context.fetch(FetchDescriptor<Exercise>(predicate: #Predicate { $0.id == id })).first
    }

    func add(_ set: SetEntry, to session: WorkoutSession) {
        session.sets.append(set)
        save()
    }

    func delete(_ set: SetEntry, from session: WorkoutSession) {
        session.sets.removeAll { $0 == set }
        context.delete(set)
        save()
    }

    func history(of exerciseID: String, excluding current: WorkoutSession?) -> [[Progression.LoggedSet]] {
        Progression.history(of: exerciseID, excluding: current, in: context)
    }

    func isNewBest(_ set: SetEntry, in session: WorkoutSession) -> Bool { session.isNewBest(set, in: context) }

    func finish(_ session: WorkoutSession) -> Bool { session.finish(in: context) }

    func summary(of session: WorkoutSession, nextKg: [String: Double], targetRestSeconds: TimeInterval) -> WorkoutSummary {
        WorkoutSummary(session: session, nextKg: nextKg, targetRestSeconds: targetRestSeconds, in: context)
    }

    func syncActivity(_ session: WorkoutSession) { WorkoutActivity.sync(session, in: context) }
}
