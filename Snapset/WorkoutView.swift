import SwiftUI
import SwiftData
import SnapsetUI

/// Shows the unfinished session if there is one (so a killed app resumes), otherwise the routine picker.
struct WorkoutView: View {
    @Environment(\.modelContext) private var context
    @Query(filter: WorkoutSession.isActive, sort: \WorkoutSession.startedAt, order: .reverse) private var active: [WorkoutSession]
    @State private var summary: WorkoutSummary?

    var body: some View {
        NavigationStack {
            if let session = active.first {
                SessionView(session: session, store: SwiftDataWorkoutStore(context: context)) { summary = $0 }
                    .id(session.persistentModelID)  // a new workout gets a fresh model
            } else {
                StartWorkoutView()
            }
        }
        .fullScreenCover(item: $summary) { summary in
            WorkoutSummaryView(summary: summary, energy: summary.liveEnergy, onEffort: { score in saveEffort(score, for: summary) }) { self.summary = nil }
        }
    }

    /// Keeps the effort with the session and, when Health is on, with the saved workout.
    private func saveEffort(_ score: Int, for summary: WorkoutSummary) {
        if let id = summary.sessionID, let session = context.model(for: id) as? WorkoutSession {
            session.effort = score
            try? context.save()
        }
        if UserDefaults.standard.object(forKey: "saveToHealth") as? Bool ?? true {
            Task { await Health.saveEffort(score, workoutEnd: summary.heartRateWindow.upperBound) }
        }
    }
}

struct StartWorkoutView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Routine.createdAt) private var routines: [Routine]
    @State private var draft: Routine?
    @State private var editingDraft = false
    @State private var countingDown: Routine?

    var body: some View {
        List {
            ForEach(routines) { routine in
                Button {
                    countingDown = routine
                    if #available(iOS 26.0, *) { LiveWorkout.shared.prepare() }  // sensors and a heart rate strap get ready during the countdown
                } label: {
                    VStack(alignment: .leading, spacing: Snap.Spacing.xs) {
                        Text(routine.name.isEmpty ? "Untitled routine" : routine.name).snapText(.sectionTitle)
                        Text("^[\(routine.items.count) exercise](inflect: true)").snapText(.secondary)
                    }
                    .frame(minHeight: Snap.Tap.min, alignment: .leading)
                }
                .tint(Color.snap.textPrimary)
                .disabled(routine.items.isEmpty)
            }
            .listRowBackground(Color.snap.surface)
            if !routines.isEmpty {
                Section {
                    Button("New routine", systemImage: "plus.circle", action: newRoutine)
                        .frame(minHeight: Snap.Tap.min)
                }
                .listRowBackground(Color.snap.surface)
            }
        }
        .snapListBackground()
        .overlay {
            if routines.isEmpty {
                ContentUnavailableView {
                    Label("No routines", systemImage: "list.bullet.rectangle")
                } description: {
                    Text("Create a routine to plan the exercises for a workout day, then start it here.")
                } actions: {
                    PrimaryButton("New routine", action: newRoutine).padding(.horizontal, Snap.Spacing.xl)
                }
            }
        }
        .navigationTitle("Start workout")
        .task {
            // No workout is running, so none should show in the Dynamic Island, and no live Health session should run.
            WorkoutActivity.end()
            if #available(iOS 26.0, *) { LiveWorkout.shared.discardOrphan() }
        }
        .fullScreenCover(item: $countingDown) { routine in
            // The session is created when the countdown ends, so the timer starts at 0:00.
            CountdownView {
                context.insert(WorkoutSession(routine: routine))
                try? context.save()
                countingDown = nil
            } onCancel: {
                countingDown = nil
                if #available(iOS 26.0, *) { LiveWorkout.shared.cancelPrepared() }
            }
        }
        .sheet(isPresented: $editingDraft, onDismiss: discardEmptyDraft) {
            if let draft {
                NavigationStack {
                    RoutineEditorView(routine: draft)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { editingDraft = false } }
                        }
                }
            }
        }
    }

    private func newRoutine() {
        let routine = Routine(name: "New routine")
        context.insert(routine)
        draft = routine
        editingDraft = true
    }

    /// Same rule as the Routines tab: a routine closed with no exercises is thrown away.
    private func discardEmptyDraft() {
        if let draft, draft.items.isEmpty { context.delete(draft) }
        try? context.save()
        draft = nil
    }
}

struct CountdownView: View {
    static let seconds = 3
    let onFinish: () -> Void
    let onCancel: () -> Void
    @State private var remaining = seconds

    var body: some View {
        VStack(spacing: 32) {
            Text("Get ready").snapText(.sectionTitle).foregroundStyle(Color.snap.textSecondary)
            ZStack {
                Circle().stroke(Color.snap.surfaceRaised, lineWidth: 14)
                Circle()
                    .trim(from: 0, to: Double(remaining) / Double(Self.seconds))
                    .stroke(Color.snap.accent, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(remaining > 0 ? "\(remaining)" : "Go")
                    .font(.system(size: 120, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.snap.textPrimary)
                    .contentTransition(.numericText(countsDown: true))
            }
            .frame(width: 240, height: 240)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(remaining > 0 ? "Starting in \(remaining)" : "Go")
            SecondaryButton("Cancel", action: onCancel).fixedSize()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.snap.background)
        .sensoryFeedback(.impact, trigger: remaining)
        .task {
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }  // Cancel dismissed the cover
                withAnimation(.linear(duration: 0.3)) { remaining -= 1 }
            }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            onFinish()
        }
    }
}

/// The workout as a roadmap: one step per planned exercise, top to bottom, with planned start times.
/// The current step is open; done steps collapse; any step can be tapped to make it current.
/// Layout only: what happens on a tap lives in WorkoutSessionModel.
struct SessionView: View {
    @AppStorage("weightUnit") private var unit: WeightUnit = .kg
    @AppStorage("goal") private var goal: Goal = .muscle
    @AppStorage("openLogSet") private var openLogSet = false  // set by Log set in the Dynamic Island
    @AppStorage("confirmFinish") private var confirmFinish = false  // set by Finish in the Dynamic Island while sets are left
    @State private var model: WorkoutSessionModel
    let onFinish: (WorkoutSummary) -> Void

    init(session: WorkoutSession, store: WorkoutStore, onFinish: @escaping (WorkoutSummary) -> Void) {
        _model = State(initialValue: WorkoutSessionModel(session: session, store: store))
        self.onFinish = onFinish
    }

    private var session: WorkoutSession { model.session }

    var body: some View {
        @Bindable var model = model
        let current = model.current
        let allDone = model.allDone
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: Snap.Spacing.xl) {
                    header
                    if allDone {
                        doneCard.id("done").transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(session.plan.enumerated()), id: \.offset) { index, planned in
                            if let exercise = model.exercise(id: planned.exerciseID) {
                                step(index: index, planned: planned, exercise: exercise, current: current)
                                    .id(index)
                            }
                        }
                    }
                }
                .padding(Snap.Spacing.l)
                .padding(.bottom, model.toast == nil ? 0 : 80)  // room to scroll the last step clear of the toast
            }
            .onAppear { if let current { proxy.scrollTo(current, anchor: .top) } }
            .onChange(of: allDone) { _, done in
                if done { withAnimation(Snap.Motion.standard) { proxy.scrollTo("done", anchor: .top) } }
            }
            .onChange(of: current) { _, new in
                if let new { withAnimation(Snap.Motion.standard) { proxy.scrollTo(new, anchor: .top) } }
            }
        }
        .background(Color.snap.background)
        .snapAnimation(value: current)
        .snapAnimation(value: session.restEndsAt)
        .snapAnimation(value: allDone)
        .sensoryFeedback(.success, trigger: allDone) { _, done in done }
        .onChange(of: model.upNext == nil) { _, finished in if !finished { model.keepGoing = false } }
        .task { await WorkoutReminders.requestAccess() }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                UndoToast(toast.message, isBest: toast.isBest) {
                    model.toast = nil
                    toast.undo()
                }
                    .padding(Snap.Spacing.l)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .snapAnimation(Snap.Motion.quick, value: model.toast)
        .sensoryFeedback(trigger: model.toast) { _, new in new.map { $0.isBest ? Snap.Haptic.newBest : Snap.Haptic.setSaved } }
        .task(id: model.toast?.id) {
            guard model.toast != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { model.toast = nil }
        }
        .task(id: session.restEndsAt) {
            guard let restEnds = session.restEndsAt else { return }
            try? await Task.sleep(for: .seconds(max(0, restEnds.timeIntervalSinceNow)))
            if !Task.isCancelled { model.restRanOut() }
        }
        .navigationTitle(session.routineName ?? "Workout")
        .navigationBarTitleDisplayMode(.inline)  // centred above the centred clock, so the header reads as one column
        // An alert, not a confirmationDialog: on iOS 26+ the dialog pops over the button instead of centering.
        .alert(session.sets.isEmpty ? "Discard this workout?" : "Finish this workout?", isPresented: $model.confirmingFinish) {
            Button("Cancel", role: .cancel) {}
            Button(session.sets.isEmpty ? "Discard" : "Finish", role: session.sets.isEmpty ? .destructive : nil, action: finish)
        } message: {
            let setsLeft = model.setsLeft
            Text(session.sets.isEmpty ? "No sets were logged, so nothing will be saved."
                                      : setsLeft > 0 ? "You still have \(setsLeft) planned \(setsLeft == 1 ? "set" : "sets") left. The \(session.sets.count) you logged will be saved."
                                      : "\(session.sets.count) sets will be saved to your history.")
        }
        .alert("Your workout is paused", isPresented: Binding(get: { model.pausedLog != nil }, set: { if !$0 { model.pausedLog = nil } }),
               presenting: model.pausedLog) { exercise in
            Button("Cancel", role: .cancel) {}
            Button("Add set") { model.resumeAndLog(exercise) }
        } message: { _ in
            Text("Adding a set starts the workout clock again. Cancel keeps it paused.")
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .log(let exercise):
                let prefill = model.prefill(for: exercise)
                SetConfirmView(exercise: exercise, targetKg: prefill.kg, targetReps: prefill.reps) { weightKg, reps in
                    model.log(exercise, weightKg: weightKg, reps: reps)
                }
            case .edit(let set):
                if let exercise = set.exercise {
                    SetConfirmView(exercise: exercise, editing: set, onDelete: { model.delete(set) }) { weightKg, reps in
                        model.change(set, weightKg: weightKg, reps: reps)
                    }
                }
            }
        }
        .onChange(of: confirmFinish, initial: true) { _, open in
            guard open else { return }
            confirmFinish = false
            model.confirmingFinish = true
        }
        .onChange(of: openLogSet, initial: true) { _, open in
            guard open else { return }
            openLogSet = false
            model.logCurrentStep()
        }
        // Keeps the Dynamic Island's next set and pause state in step with this screen.
        .task(id: "\(session.sets.count)-\(String(describing: session.pausedAt))-\(String(describing: session.restEndsAt))-\(goal.rawValue)-\(unit.rawValue)") {
            model.syncActivity()
        }
        .task(id: "\(goal.rawValue)-\(unit.rawValue)") {
            model.goal = goal
            model.unit = unit
            model.refreshTargets()
        }
    }

    private func finish() {
        if let summary = model.finish() { onFinish(summary) }
    }

    private var doneCard: some View {
        VStack(alignment: .leading, spacing: Snap.Spacing.m) {
            VStack(alignment: .leading, spacing: Snap.Spacing.xs) {
                Text("That's every set.").snapText(.sectionTitle).foregroundStyle(Color.snap.textPrimary)
                Text("Finish to save it to your history, or keep going if you want an extra set.").snapText(.secondary)
            }
            PrimaryButton("Finish workout", systemImage: "checkmark", style: .finish, action: finish)
            SecondaryButton("Keep going") { model.keepGoing = true }
        }
        .padding(Snap.Spacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.snap.surface, in: .rect(cornerRadius: Snap.Radius.card))
    }

    private var header: some View {
        VStack(spacing: Snap.Spacing.m) {
            VStack(spacing: Snap.Spacing.xs) {
                // The workout clock is the screen's main number. Paused, it turns the resume colour; the Resume button says the word.
                // It keeps running through rests (total activity time); only Pause stops it, and turns it orange.
                ElapsedTime(times: session.times)
                    .snapText(.heroNumber)
                    .foregroundStyle(session.pausedAt == nil ? Color.snap.textPrimary : Color.snap.actionResume)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .accessibilityLabel(session.pausedAt == nil ? "Workout time" : "Workout paused")
                WorkoutMetaLine(heartRate: LiveMetrics.heartRate, startedAt: session.startedAt, sets: session.sets.count)
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
            WorkoutControls(paused: session.pausedAt != nil, togglePause: model.togglePause) {
                model.confirmingFinish = true
            }
        }
    }

    @ViewBuilder
    private func step(index: Int, planned: PlannedExercise, exercise: Exercise, current: Int?) -> some View {
        let logged = model.sets(of: exercise)
        let done = logged.count >= planned.targetSets
        let target = model.targets[exercise.id]
        let reps = (target?.reps).map(Self.repsText) ?? "\(planned.targetReps ?? goal.repRange.lowerBound) reps"
        let state: RoadmapStepState = index == current ? .current : done ? .done : .upcoming
        let detail = switch state {
        case .done: "Done. \(logged.count) sets of \(exercise.name.lowercased())."
        case _ where !logged.isEmpty: "\(logged.count) of \(planned.targetSets) sets · \(reps)"
        default: "\(planned.targetSets) sets · about \(minutes(for: planned)) min"
        }
        RoadmapStep(title: exercise.name, detail: detail, state: state,
                    isLast: index == session.plan.count - 1, onSelect: { model.chosen = index }) {
            if session.restEndsAt != nil {
                // Between sets the step goes quiet: the countdown and what comes next.
                // Only this leaf ticks each second, on the workout clock's seconds, so the two numbers change together.
                TimelineView(.periodic(from: session.times.tickStart, by: 1)) { timeline in
                    RestTimer(remaining: (session.restRemaining(at: timeline.date) ?? 0).rounded(), total: session.restSeconds,
                              paused: session.pausedAt != nil, next: model.nextLine) {
                        model.endRest()
                    } onAddThirty: {
                        model.addRest(30)
                    }
                }
                setRows(logged)
            } else {
                ExerciseDemo(exercise: exercise)
                if target?.change == .start {
                    Text("First time? Watch the loop, then go light.").snapText(.secondary)
                }
                if let target { TargetBlock(target: target, unit: unit) }
                setRows(logged)
                // Only the step with sets still to do gets the orange button; while paused, Resume has it.
                if done {
                    SecondaryButton("Log another set", systemImage: "plus") { model.requestLog(exercise) }
                } else {
                    PrimaryButton("Log set", style: session.pausedAt == nil ? .accent : .neutral) { model.requestLog(exercise) }
                }
            }
        }
    }

    private func setRows(_ logged: [SetEntry]) -> some View {
        ForEach(Array(logged.enumerated()), id: \.element.id) { index, set in
            Button { model.sheet = .edit(set) } label: {
                SetRow(number: index + 1, weight: unit.fromKg(set.weightKg), reps: set.reps, unit: unit.rawValue)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edit this set")
            .contextMenu {
                Button("Edit set", systemImage: "pencil") { model.sheet = .edit(set) }
                Button("Delete set", systemImage: "trash") { model.delete(set) }
            }
        }
    }

    static func repsText(_ reps: ClosedRange<Int>) -> String {
        reps.count == 1 ? "\(reps.lowerBound) reps" : "\(reps.lowerBound) to \(reps.upperBound) reps"
    }

    /// About how long a step takes: every set plus the rest after it.
    private func minutes(for planned: PlannedExercise) -> Int {
        max(1, Int((Double(planned.targetSets * (Self.secondsPerSet + goal.restSeconds)) / 60).rounded()))
    }

    /// shortcut: a fixed guess at how long one set takes; upgrade once timed sets are measured.
    private static let secondsPerSet = 40
}

/// One centred line under the clock: the live heart rate (iOS 26, with a paired strap), when it started and the sets logged.
/// The parts stack at accessibility text sizes rather than cut off.
private struct WorkoutMetaLine: View {
    let heartRate: Int?
    let startedAt: Date
    let sets: Int

    var body: some View {
        // A workout left open overnight shows its date, so a stale one is easy to spot.
        let today = Calendar.current.isDateInToday(startedAt)
        let started = Text("Started \(startedAt.formatted(date: today ? .omitted : .abbreviated, time: .shortened))")
        let logged = Text("\(sets) \(sets == 1 ? "set" : "sets") logged")
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Snap.Spacing.s) {
                if let heartRate {
                    bpm(heartRate)
                    Text("·")
                }
                started
                Text("·")
                logged
            }
            VStack(spacing: Snap.Spacing.xs) {
                if let heartRate { bpm(heartRate) }
                started
                logged
            }
        }
        .snapText(.secondary)
        .lineLimit(1)
    }

    private func bpm(_ value: Int) -> some View {
        HStack(spacing: Snap.Spacing.xs) {
            Image(systemName: "heart.fill").foregroundStyle(Color.snap.heartRate)
            Text("\(value) bpm").monospacedDigit().contentTransition(.numericText())
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Heart rate \(value) beats per minute")
    }
}

/// Pause or Resume, and Finish, under the timer, each in its action colour; sets are logged from the current step below.
private struct WorkoutControls: View {
    let paused: Bool
    let togglePause: () -> Void
    let finish: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Stacked at accessibility text sizes, where two side by side would cut off their words.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Snap.Spacing.s))
                                                  : AnyLayout(HStackLayout(spacing: Snap.Spacing.s))
        layout {
            if paused {
                PrimaryButton("Resume", systemImage: "play.fill", style: .resume, action: togglePause)
            } else {
                PrimaryButton("Pause", systemImage: "pause.fill", style: .pause, action: togglePause)
            }
            PrimaryButton("Finish", systemImage: "checkmark", style: .finish, action: finish)
        }
    }
}

/// Number first, then the reason, so the next weight reads at a glance.
private struct TargetBlock: View {
    let target: Progression.Target
    let unit: WeightUnit

    var body: some View {
        let reps = SessionView.repsText(target.reps)
        VStack(alignment: .leading, spacing: Snap.Spacing.s) {
            if let kg = target.weightKg, target.change != .start {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: Snap.Spacing.s) {
                        Text(unit.fromKg(kg).formatted(.number.precision(.fractionLength(0...1)))).snapText(.heroNumber)
                        Text(unit.rawValue).snapText(.heroUnit)
                    }
                    Text("× \(reps) · \(target.sets) sets").snapText(.body)
                }
                .foregroundStyle(Color.snap.textPrimary)
                .accessibilityElement(children: .combine)
                StatusBadge(target.change.status)
            } else {
                Text(reps).snapText(.numberMedium).foregroundStyle(Color.snap.textPrimary)
            }
            Text(target.reason).snapText(.secondary)
        }
    }
}

private extension Progression.Target.Change {
    var status: StatusBadge.Status {
        switch self {
        case .increase: .up
        case .decrease: .lighter
        case .hold, .start: .hold
        }
    }
}
