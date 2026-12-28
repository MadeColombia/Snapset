import Foundation
import Testing
import SwiftData
@testable import Snapset

@MainActor
struct WorkoutSessionModelTests {
    let container: ModelContainer  // must outlive the context, or SwiftData traps
    let context: ModelContext
    let press = Exercise(id: "machine.chest-press", name: "Chest Press", equipment: .machine)
    let row = Exercise(id: "cable.cable-row", name: "Cable Row", equipment: .cable)
    let session: WorkoutSession
    let model: WorkoutSessionModel

    init() throws {
        container = try ModelContainer(
            for: Exercise.self, Routine.self, RoutineItem.self, WorkoutSession.self, SetEntry.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
        context.insert(press)
        context.insert(row)
        session = WorkoutSession()
        session.plan = [PlannedExercise(exerciseID: press.id, targetSets: 2), PlannedExercise(exerciseID: row.id, targetSets: 1)]
        context.insert(session)
        try context.save()
        model = WorkoutSessionModel(session: session, store: SwiftDataWorkoutStore(context: context))
    }

    @Test func loggingAdvancesTheStepAndStartsARest() {
        #expect(model.upNext == 0)
        model.log(press, weightKg: 40, reps: 10)
        #expect(model.upNext == 0)
        #expect(session.restEndsAt != nil)
        #expect(model.toast?.message == "Set saved")  // the first set has nothing to beat
        model.log(press, weightKg: 40, reps: 10)
        #expect(model.upNext == 1)
        #expect(model.setsLeft == 1)
    }

    @Test func theLastSetEndsTheRestAndResumesAPause() {
        model.log(press, weightKg: 40, reps: 10)
        model.log(press, weightKg: 40, reps: 10)
        model.togglePause()
        #expect(session.pausedAt != nil)
        model.log(row, weightKg: 30, reps: 12)
        #expect(model.upNext == nil)
        #expect(session.pausedAt == nil)
        #expect(session.restEndsAt == nil)
        #expect(model.allDone)
        model.keepGoing = true
        #expect(!model.allDone)
    }

    @Test func undoRemovesTheLoggedSet() throws {
        model.log(press, weightKg: 40, reps: 10)
        model.toast?.undo()
        #expect(session.sets.isEmpty)
        #expect(session.restEndsAt == nil)
        #expect(try context.fetchCount(FetchDescriptor<SetEntry>()) == 0)
    }

    @Test func deleteThenUndoPutsTheSetBack() throws {
        model.log(press, weightKg: 40, reps: 10)
        let set = try #require(session.sets.first)
        model.delete(set)
        #expect(session.sets.isEmpty)
        model.toast?.undo()
        #expect(session.sets.count == 1)
        #expect(session.sets.first?.weightKg == 40)
    }

    @Test func setsLeftCountsOnlyPlannedSets() {
        #expect(model.setsLeft == 3)
        model.log(press, weightKg: 40, reps: 10)
        model.log(press, weightKg: 40, reps: 10)
        model.log(press, weightKg: 40, reps: 10)  // an extra set doesn't count against the row
        #expect(model.setsLeft == 1)
    }

    @Test func pausedLogAsksFirst() {
        model.togglePause()
        model.requestLog(press)
        #expect(model.pausedLog === press)
        #expect(model.sheet == nil)
    }

    @Test func finishingWithNoSetsDiscards() throws {
        #expect(model.finish() == nil)
        #expect(try context.fetchCount(FetchDescriptor<WorkoutSession>()) == 0)
    }
}
