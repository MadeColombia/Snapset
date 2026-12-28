import Foundation
import SwiftData

/// Everything the workout screen decides, apart from layout: which step is current, logging and undo, rest, and finishing.
@Observable @MainActor
final class WorkoutSessionModel {
    enum Sheet: Identifiable {
        case log(Exercise)
        case edit(SetEntry)

        var id: PersistentIdentifier {
            switch self {
            case .log(let exercise): exercise.persistentModelID
            case .edit(let set): set.persistentModelID
            }
        }
    }

    struct Toast: Equatable {
        let id = UUID()
        let message: String
        let isBest: Bool
        let undo: () -> Void

        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    let session: WorkoutSession
    @ObservationIgnored private let store: WorkoutStore
    @ObservationIgnored private var exercises: [String: Exercise] = [:]
    var goal: Goal
    var unit: WeightUnit
    var sheet: Sheet?
    var confirmingFinish = false
    var targets: [String: Progression.Target] = [:]
    var chosen: Int?  // a step the lifter tapped; nil follows the plan
    var toast: Toast?
    var keepGoing = false  // "Keep going" on the all-sets-done card hides it until the plan has sets to do again
    var pausedLog: Exercise?  // Log set tapped while paused: ask before the clock runs again

    init(session: WorkoutSession, store: WorkoutStore, goal: Goal = .muscle, unit: WeightUnit = .kg) {
        self.session = session
        self.store = store
        self.goal = goal
        self.unit = unit
    }

    func exercise(id: String) -> Exercise? {
        if let cached = exercises[id] { return cached }
        let found = store.exercise(id: id)
        if let found { exercises[id] = found }  // a miss is asked again, in case the exercise is added later
        return found
    }

    var current: Int? { chosen ?? upNext }

    /// Plan position of the first exercise with sets still to do, or nil when every planned set is logged.
    var upNext: Int? {
        session.plan.indices.first { index in
            let planned = session.plan[index]
            return session.sets.filter { $0.exercise?.id == planned.exerciseID }.count < planned.targetSets
        }
    }

    /// Every planned set is logged: ask once, on the screen, instead of ending the workout on its own,
    /// since people often add an extra set.
    var allDone: Bool { upNext == nil && !session.sets.isEmpty && !keepGoing }

    func sets(of exercise: Exercise) -> [SetEntry] {
        session.sets.filter { $0.exercise?.id == exercise.id }.sorted { $0.loggedAt < $1.loggedAt }
    }

    /// Planned sets not logged yet, for the finish alert.
    var setsLeft: Int {
        session.plan.reduce(0) { left, planned in
            left + max(0, planned.targetSets - session.sets.filter { $0.exercise?.id == planned.exerciseID }.count)
        }
    }

    /// "Next: 42.5 kg × 10" under the rest timer: another set of the current exercise, or the first set of the next one.
    var nextLine: String? {
        if let index = current, let exercise = exercise(id: session.plan[index].exerciseID),
           sets(of: exercise).count < session.plan[index].targetSets, let last = sets(of: exercise).last {
            return "Next: " + load(kg: last.weightKg, reps: last.reps)
        }
        guard let index = upNext, let exercise = exercise(id: session.plan[index].exerciseID) else { return nil }
        guard let target = targets[exercise.id], let kg = target.weightKg else { return "Next: \(exercise.name)" }
        return "Next: \(exercise.name), " + load(kg: kg, reps: target.reps.lowerBound)
    }

    func load(kg: Double, reps: Int) -> String {
        kg > 0 ? "\(unit.format(kg: kg)) × \(reps)" : "\(reps) reps"
    }

    /// Recomputes targets after the goal or unit changes.
    func refreshTargets() {
        targets = nextTargets(excluding: session)
    }

    /// Targets per exercise from past sessions; pass nil to include this one (the post-workout summary).
    private func nextTargets(excluding current: WorkoutSession?) -> [String: Progression.Target] {
        var result: [String: Progression.Target] = [:]
        for planned in session.plan {
            guard let exercise = exercise(id: planned.exerciseID) else { continue }
            result[exercise.id] = Progression.next(goal: goal, equipment: exercise.equipment, unit: unit, sets: planned.targetSets, reps: planned.targetReps,
                                                   sessions: store.history(of: exercise.id, excluding: current))
        }
        return result
    }

    /// The target pre-fills the first set; later sets repeat what was just lifted.
    func prefill(for exercise: Exercise) -> (kg: Double?, reps: Int?) {
        let target = sets(of: exercise).isEmpty ? targets[exercise.id] : nil
        return (target?.weightKg, target?.change == .hold ? nil : target?.reps.lowerBound)
    }

    // MARK: Actions

    func togglePause() {
        session.togglePause()
        store.save()
    }

    func endRest() {
        session.endRest()
        store.save()
    }

    func addRest(_ seconds: Double) {
        session.addRest(seconds)
        store.save()
    }

    /// The rest ran out. A pause holds the rest; resuming moves its end (WorkoutTimes.togglePause) and restarts the wait.
    func restRanOut() {
        guard session.pausedAt == nil else { return }
        session.settleRest()
        store.save()
    }

    /// Log set in the Dynamic Island: open Set confirm for the current step.
    func logCurrentStep() {
        if let index = current, let exercise = exercise(id: session.plan[index].exerciseID) { requestLog(exercise) }
    }

    /// Opens Set confirm, or first asks to resume when the workout is paused.
    func requestLog(_ exercise: Exercise) {
        if session.pausedAt != nil { pausedLog = exercise } else { sheet = .log(exercise) }
    }

    /// "Add set" on the paused alert: resume, then log.
    func resumeAndLog(_ exercise: Exercise) {
        togglePause()
        sheet = .log(exercise)
    }

    func log(_ exercise: Exercise, weightKg: Double, reps: Int) {
        let entry = SetEntry(exercise: exercise, weightKg: weightKg, reps: reps)
        store.add(entry, to: session)  // saved at once so a killed app loses nothing
        let isBest = store.isNewBest(entry, in: session)
        toast = Toast(message: isBest ? "New best: \(load(kg: weightKg, reps: reps)) on \(exercise.name.lowercased())!" : "Set saved",
                      isBest: isBest) { [self] in
            session.endRest()
            store.delete(entry, from: session)
        }
        // A finished step hands over to the next one with sets to do.
        if let index = chosen, sets(of: exercise).count >= session.plan[index].targetSets { chosen = nil }
        // Also resumes a paused workout: logging a set means training again.
        if upNext == nil {
            if session.pausedAt != nil { session.togglePause() }
            session.endRest()
        } else {
            session.startRest(Double(goal.restSeconds))
        }
        store.save()
    }

    func change(_ set: SetEntry, weightKg: Double, reps: Int) {
        let old = (set.weightKg, set.reps)
        set.weightKg = weightKg
        set.reps = reps
        store.save()
        // Checked again, so a corrected typo can make (or stop being) a best.
        let isBest = set.exercise.map { exercise in
            store.isNewBest(set, in: session) ? "New best: \(load(kg: weightKg, reps: reps)) on \(exercise.name.lowercased())!" : nil
        } ?? nil
        toast = Toast(message: isBest ?? "Set updated", isBest: isBest != nil) { [store] in
            set.weightKg = old.0
            set.reps = old.1
            store.save()
        }
    }

    func delete(_ set: SetEntry) {
        guard let exercise = set.exercise else { return store.delete(set, from: session) }
        let copy = (set.weightKg, set.reps, set.loggedAt)
        store.delete(set, from: session)
        toast = Toast(message: "Set deleted", isBest: false) { [self] in
            store.add(SetEntry(exercise: exercise, weightKg: copy.0, reps: copy.1, loggedAt: copy.2), to: session)
        }
    }

    /// Ends the workout. Nil when it was discarded (no sets) or already finished.
    func finish() -> WorkoutSummary? {
        var liveKcal: Double?
        if #available(iOS 26.0, *) { liveKcal = LiveWorkout.shared.measuredKcal(startedAt: session.startedAt) }  // before finish stops it
        guard store.finish(session) else { return nil }
        let nextKg = nextTargets(excluding: nil).compactMapValues { target in
            target.change == .increase ? target.weightKg : nil
        }
        var summary = store.summary(of: session, nextKg: nextKg, targetRestSeconds: Double(goal.restSeconds))
        summary.liveKcal = liveKcal
        return summary
    }

    func syncActivity() {
        store.syncActivity(session)
    }
}
