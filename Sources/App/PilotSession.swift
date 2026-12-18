#if !LAB_PAD
import Combine
import SwiftUI
import UIKit

/// The one owner of "what is MuseDive doing now": bringing the board and the capture up, waiting for an
/// instruction, running a plan or setting the phone up. Everything that may send input goes through here, one at a time.
@MainActor
final class PilotSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing(String)
        case ready
        case waiting
        case running(String)
    }

    struct Record: Identifiable {
        let id = UUID()
        let at: Date
        let source: String
        let plan: PilotPlan
        let report: RunReport
    }

    /// The instruction the paired bridge has always sent for the battery screen; it maps to a plan kept on the phone.
    static let batteryGoal = "Show the Battery screen in iPhone Settings. Do not change settings."
    static let batteryPlan = PilotPlan(steps: [
        .open(names: ["Settings", "設定"]),
        .tap(labels: ["Battery", "バッテリー"]),
        .see(labels: ["Low Power Mode", "View All Battery Usage", "低電力モード", "バッテリーの状態"]),
    ])

    private(set) var stepProgress = 0.0
    let link = AdvLink()
    let screen = ScreenFeed()
    let bridge = RelayBridge()
    let muse = MuseBridge()
    let keyboard = KeyboardBridgeServer()
    /// "話しかける": the one-button voice turn with Muse (TalkController.swift).
    private(set) lazy var talker = TalkController(session: self)
    private(set) lazy var workSignal = WorkSignal(session: self)
    private(set) lazy var bubble = AgentBubble(session: self, talker: talker)
    /// The session of the running app, for a shortcut that runs while Adv Pilot is in the background.
    static weak var current: PilotSession?
    // An audio intent can run before SwiftUI creates a scene.
    static let shared = PilotSession()
    let clock = HostClock()
    @Published private(set) var phase = Phase.idle
    @Published private(set) var note = String(localized: "Press “Prepare and wait”: MuseDive connects the board, shares the screen and lines up the pointer, then waits for Muse.") { didSet { noteIsProblem = false } }
    @Published private(set) var noteIsProblem = false
    @Published private(set) var calibration: PointerCalibration?
    @Published private(set) var history = [Record]()
    @Published private(set) var waitEnds: Date?
    @Published var allowTyping = true
    /// 0 = until stopped by hand.
    @Published var waitSeconds = 0
    @Published var listenToMuse = true
    @Published var listenToBridge = true
    @Published var listenToBoard = true
    /// Why the relay could not be asked for an instruction, while waiting; nil when the last poll went through.
    @Published private(set) var bridgeProblem: String?
    private var board = BoardQueue()
    /// Muse commands being carried out right now (each may move the pointer and read the screen).
    private var commandsAtWork = 0
    /// Around the pointer adjustment, which clicks all over the screen: anything floating over it (the agent's
    /// window) has to step aside and may come back after.
    var pointerWorkBegins: (() async -> Void)?
    var pointerWorkEnds: (() async -> Void)?
    /// Answers owed to the board. Its link carries one command at a time and a plan's commands must not find it
    /// taken, so an answer goes out when nothing else is using the link.
    private var owed = [String]()
    private var answering: Task<Void, Never>?
    private let calibrator = PointerCalibrator()
    private lazy var controller = PhoneController(session: self)
    /// Stage notes of the last run (no screen text), for the diagnostics view and device tests.
    private(set) var trace = [String]()
    private var work: Task<Void, Never>?
    /// What was stopped last, until it has let go of the board and the capture.
    private var ending: Task<Void, Never>?
    private var current: UUID?
    private var leftTheFront = false
    /// What cancelled the last plan, when it was not the user's stop (that also ends the link to Muse).
    private(set) var stopCause: RunReport.StopCause?
    /// A stop that already wrote why the run ended; the cancelled run then leaves that note alone.
    private(set) var stopNoted = false
    /// "Let MuseDive set up the rest" (PilotSession+Setup.swift).
    let selfSetup = SelfSetupState()
    private var executor: PlanExecutor?
    private var watchers = Set<AnyCancellable>()

    init() {
        defer { Self.current = self }
        IntentTrace.note("session started")
        // The board repeats its state every two seconds; only a connection or a capture that was up and went away counts.
        link.$hid.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected {
                IntentTrace.note("hid lost")
                if self?.executor != nil { self?.stopCause = .inputLost }
                self?.executor?.cancel()
                self?.dropBoardJobs()
            }
        }.store(in: &watchers)
        muse.$connected.removeDuplicates().dropFirst().sink { [weak self] connected in
            if !connected { self?.controller.gate.expireAll() }
        }.store(in: &watchers)
        screen.$isSharing.removeDuplicates().dropFirst().sink { [weak self] sharing in
            IntentTrace.note("sharing=\(sharing)")
            if !sharing { self?.interrupted(String(localized: "Screen sharing stopped")) }
        }.store(in: &watchers)
        link.onBoard = { [weak self] message in self?.received(message) }
        muse.onInvoke = { [weak self] command, params in
            guard let self else { return ["ok": false, "error": "session ended"] }
            if self.talker.automaticStartup {
                IntentTrace.note(CommandTrace.refused(command: command, why: "startup"))
                return ["ok": false, "error": "The iPhone is still starting screen sharing. Try again in a few seconds."]
            }
            if self.screen.isSharing, !self.link.hid || !self.link.paired, command != "device.health" {
                IntentTrace.note(CommandTrace.refused(command: command, why: "hid"))
                return ["ok": false, "error": "The ESP32 board's Bluetooth input to the iPhone is not connected. "
                        + "Wait until device.health shows hid_connected true."]
            }
            if let verb = MuseActivity.verb(for: command) {
                let doing = String(localized: "Muse at work: \(verb)")
                if self.note != doing { self.note = doing }
            }
            let canPaint = !self.screenInUse
            self.commandsAtWork += 1
            defer { self.commandsAtWork -= 1 }
            let phone = command.hasPrefix("phone.")
            let atWork = !phone && command != "device.health"
            let arrived = HostClock.seconds
            let top = phone && PhoneCommand.needsTop(command, params: params, height: Double(self.calibration?.screen.height ?? 0))
            // The wait for the result banner is the app's own, not time in line.
            let limit = PhoneCommand.queueLimit(timeout: MuseBridge.timeoutSeconds(command), command: command)
                + (top ? FinishNotifier.shared.bannerWait : 0)
            let reservation = command == "device.health" ? nil : self.controller.gate.reserve(limit: .seconds(limit))
            if atWork { self.workSignal.invoked() }
            if phone {
                await self.workSignal.begin(canPaint: canPaint, needsTop: top)
            } else if command == "camera.capture" { await self.workSignal.clearToast() }
            let result = await self.controller.handle(command: command, params: params, reservation: reservation, arrived: arrived)
            if result["ok"] as? Bool != true { IntentTrace.note(CommandTrace.failure(command: command, result: result)) }
            if phone { self.workSignal.end(ok: result["ok"] as? Bool == true) }
            // Muse may have replied while the call ran: that reply was not its answer either.
            if atWork { self.workSignal.invoked() }
            return result
        }
    }

    var busy: Bool { work != nil }
    /// The pointer is being found or moved by comparing screen frames: anything that moves on screen by itself, like
    /// the floating agent, has to hold still meanwhile.
    var screenInUse: Bool {
        if commandsAtWork > 0 || executor != nil { return true }
        switch phase {
        case .preparing, .running: return true
        case .idle, .ready, .waiting: return false
        }
    }
    private var readiness: ShareStartup.Readiness {
        .init(sharing: screen.isSharing, calibrated: calibration != nil, hid: link.hid, paired: link.paired)
    }
    var prepared: Bool { readiness.canControl }

    // MARK: Starting and stopping

    func prepareAndWait(shareFirst: Bool = false) { start(shareFirst: shareFirst) { await $0.waitForInstructions() } }
    func resumeForShortcut() { start(unseen: true) { await $0.waitForInstructions() } }
    func prepareOnly() { start { $0.phase = .ready; $0.note = String(localized: "Ready") } }
    func runLocally(_ plan: PilotPlan) {
        start { session in
            _ = await session.execute(plan, source: String(localized: "This iPhone"), limit: nil)
            guard !Task.isCancelled else { return }
            await session.settleAfterWork()
        }
    }

    /// Nothing is awaited any more: the capture may stay on only while MuseDive itself is on screen.
    func settleAfterWork() async {
        if UIApplication.shared.applicationState == .active, readiness.canWait {
            phase = .ready
        } else {
            phase = .idle
            await screen.stop()
        }
    }
    func recalibrate() {
        guard work == nil else { return }
        calibration = nil
        UserDefaults.standard.removeObject(forKey: Self.savedCalibrationKey)
        prepareOnly()
    }

    #if DEBUG
    func reportMeasurement(_ result: String) { note = result }
    #endif

    private static let savedCalibrationKey = "pointerCalibration"

    func savedCalibration() -> PointerCalibration? {
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen else { return nil }
        return SavedCalibration.decode(UserDefaults.standard.data(forKey: Self.savedCalibrationKey), screen: screen.bounds.size)
    }

    /// Preparation that needs nothing on screen, so it can run over another app: the screen sharing still runs and
    /// the pointer's calibration is known (only the app can ask for the sharing or measure the pointer).
    var canPrepareUnseen: Bool { screen.isSharing && (calibration ?? savedCalibration()) != nil }

    /// The in-app check that a click arrives where it is aimed: the pointer goes to the middle of `region` (points)
    /// and clicks once; `wasTapped` tells whether the region received it.
    func clickTest(region: CGRect, wasTapped: @escaping @MainActor () -> Bool) {
        start { session in
            defer { session.phase = session.readiness.canWait ? .ready : .idle; session.screen.measureColour(in: nil) }
            guard let calibration = session.calibration, UIApplication.shared.applicationState == .active else {
                session.note = String(localized: "Keep \(AppName.display) open while testing"); return
            }
            session.phase = .running(String(localized: "Click test"))
            let size = calibration.screen
            session.screen.measureColour(in: CGRect(x: region.minX / size.width, y: region.minY / size.height,
                                                    width: region.width / size.width, height: region.height / size.height))
            let way = PointerMath.approach(to: CGPoint(x: region.midX, y: region.midY), calibration)
            do {
                try await session.link.send(way.fromHomeDown ? "home down" : "home")
                if way.dx != 0 { try await session.link.send("move \(way.dx) 0 \(PointerCalibration.speed)") }
                if way.dy != 0 { try await session.link.send("move 0 \(way.dy) \(PointerCalibration.speed)") }
                await session.clock.sleep(0.2)
                guard UIApplication.shared.applicationState == .active else { session.note = String(localized: "The screen left \(AppName.display), so the click test stopped"); return }
                let sentAt = session.clock.now
                try await session.link.send("click")
                var colourChanged = false
                for _ in 0..<25 {
                    await session.clock.sleep(0.1)
                    if let colour = session.screen.colour, colour.at > sentAt, colour.green > 0.5 { colourChanged = true }
                    if wasTapped(), colourChanged { break }
                }
                if wasTapped(), colourChanged { session.notePointerSeen() }
                session.note = !wasTapped() ? String(localized: "The click did not reach the red square. Try Details › Line up the pointer again.")
                    : colourChanged ? String(localized: "Success: the click arrived, and the shared screen turned from red to green too.")
                    : String(localized: "The click arrived, but the shared screen did not show the colour change.")
            } catch {
                session.note = String(localized: "No answer from the board: \(error.localizedDescription)")
            }
        }
    }

    /// `always` runs when the work ends, however it ends: also when the bring-up failed or the work was stopped.
    func start(shareFirst: Bool = false, unseen: Bool = false, always: (@MainActor (PilotSession) -> Void)? = nil,
               _ then: @escaping @MainActor (PilotSession) async -> Void) {
        guard work == nil else { always?(self); return }
        let turn = UUID()
        current = turn
        let before = ending
        work = Task { [weak self] in
            await before?.value
            guard let self else { return }
            if !Task.isCancelled, await bringUp(shareFirst: shareFirst, unseen: unseen), !Task.isCancelled { await then(self) }
            always?(self)
            // A stopped task may end after the next one has started; only the task whose turn it is clears the slot.
            if current == turn { work = nil }
        }
    }

    func stop(caller: StaticString = #function) {
        IntentTrace.note("stop by \(caller)")
        halt(String(localized: "Stopped. Screen sharing and the link to Muse are off too."))
    }

    /// Ends whatever is going on and leaves nothing behind that could act later: no capture, no relay that still
    /// believes the phone is waiting, no instruction in the queue.
    private func halt(_ text: String) {
        executor?.cancel()
        muse.disconnect()
        keyboard.stop()
        let stopped = work, earlier = ending
        work?.cancel(); work = nil
        waitEnds = nil
        dropBoardJobs()
        phase = .idle
        note = text
        stopNoted = true
        ending = Task { [bridge, screen] in
            await earlier?.value
            await stopped?.value
            if bridge.connected { _ = try? await bridge.next(armed: false) }
            await screen.stop()
        }
    }

    /// Screen capture runs in the background only while an instruction is awaited or carried out.
    func movedToBackground() {
        leftTheFront = true
        if case .idle = phase { Task { await screen.stop() } }
        if case .ready = phase { phase = .idle; Task { await screen.stop() } }
    }

    /// Someone brought MuseDive back while a plan was at work elsewhere: the plan would go on clicking on this screen.
    /// Setting the phone up comes back to MuseDive on purpose.
    func cameToFront() {
        guard leftTheFront, executor != nil, !selfSetup.running else { return }
        stopCause = .appOpened
        executor?.cancel()
        note = String(localized: "\(AppName.display) was opened, so the running steps were stopped.")
        stopNoted = true
    }

    private func interrupted(_ reason: String) {
        guard phase != .idle else { return }
        halt(reason)
        noteIsProblem = true
    }

    // MARK: Bring-up

    private func bringUp(shareFirst: Bool, unseen: Bool) async -> Bool {
        if unseen && !canPrepareUnseen { return false }
        let startingShare = shareFirst && !screen.isSharing
        if startingShare {
            guard await requestSharing() else { return false }
        }
        if !link.hid || !link.paired {
            phase = .preparing(String(localized: "Connecting to the board"))
            link.find()
            if !(await until(15, { self.link.hid && self.link.paired })) {
                // No-board test build: continue to screen sharing so the capture path can be verified.
                phase = .preparing(String(localized: "No board; testing screen sharing only"))
            }
        }
        if !screen.isSharing {
            guard !unseen, await requestSharing() else { return false }
        }
        if calibration == nil { calibration = savedCalibration() }
        if calibration == nil && link.hid && link.paired {
            guard !unseen else { return false }
            phase = .preparing(String(localized: "Lining up the pointer starts when the sheet is closed"))
            // The system sheet floats over this app; clicks sent before it is gone would land on it.
            guard await until(60, { UIApplication.shared.applicationState == .active }),
                  await stays(0.8, { UIApplication.shared.applicationState == .active }) else {
                return fail(String(localized: "\(AppName.display) was not on screen, so the pointer could not be lined up"))
            }
            guard await calibratePointer() else { return false }
        }
        return !Task.isCancelled
    }

    private func requestSharing() async -> Bool {
        phase = .preparing(String(localized: "Getting screen sharing ready"))
        guard await until(5, { self.screen.mayAsk && UIApplication.shared.applicationState == .active }) else {
            return fail(String(localized: "Open \(AppName.display)"))
        }
        let startup = talker.automaticStartup
        if startup && (!link.hid || !link.paired) {
            phase = .preparing(String(localized: "Connecting to the board"))
            link.find()
            // Bound the extra wait before offering manual consent if the board is offline.
            _ = await until(6, { self.link.hid && self.link.paired })
        }
        guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return fail(String(localized: "Open \(AppName.display)")) }
        var reason: String?
        if startup {
            calibration = savedCalibration()
            let target = ShareStartup.Layout.current?.registeredPoint != nil
            switch ShareStartup.preflight(connected: link.hid && link.paired, calibrated: calibration != nil, target: target) {
            case .offline:
                guard calibration != nil else { return fail(String(localized: "Lining up the pointer needs the board")) }
                reason = String(localized: "The board is not connected")
            case .calibrate:
                talker.preparationHint(String(localized: "Lining up the pointer. Please do not touch the screen."))
                guard await calibratePointer() else { return false }
                if !target { reason = Self.unmeasuredLayout }
            case .unmeasured: reason = Self.unmeasuredLayout
            case .automatic: break
            }
        }
        guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return fail(String(localized: "Open \(AppName.display)")) }
        let point = startup && reason == nil ? pickerPoint : nil
        phase = .preparing(String(localized: "Starting screen sharing. Please do not touch the screen."))
        let manualLayout = startup && point == nil ? ShareStartup.Layout.current : nil
        let outcome = await presentPicker(at: point)
        guard !Task.isCancelled else { return false }
        switch pickerState {
        case .missing:
            IntentTrace.note("picker missing")
            await screen.stop()
            return fail(String(localized: "The sharing sheet did not appear. Press again."))
        case .presented:
            let press = String(localized: "Press “\(SystemPath.shareEntireScreen())”")
            let why = reason ?? outcome ?? String(localized: "The screen changed on the way")
            let hint = startup ? String(localized: "\(why). \(press) (the round button stops this)") : press
            phase = .preparing(hint)
            talker.preparationHint(hint)
        case .finished: break
        }
        // A selection callback can follow the foreground transition. Give it one second to arrive.
        var missingSince: Double?
        guard await until(90, {
            if !self.screen.choosing { return true }
            guard self.pickerState == .missing else { missingSince = nil; return false }
            if let missingSince { return self.clock.now - missingSince >= 1 }
            missingSince = self.clock.now
            return false
        }) else {
            await screen.stop()
            return fail(String(localized: "Screen sharing did not start. Press again."))
        }
        guard !Task.isCancelled else { return false }
        if pickerState == .missing {
            await screen.stop()
            return fail(String(localized: "The sharing sheet closed. Press again."))
        }
        if startup, screen.isSharing {
            let hint = String(localized: "If the sheet stays, tap outside it")
            phase = .preparing(hint)
            talker.preparationHint(hint)
            await closeDisplaySheet(manualLayout: manualLayout)
        }
        return screen.isSharing || fail(screen.message)
    }

    private func calibratePointer() async -> Bool {
        await pointerWorkBegins?()
        let adjusted = await talker.withStartupInput { await self.adjustPointer() }
        await pointerWorkEnds?()
        return adjusted && !Task.isCancelled
    }

    private func adjustPointer() async -> Bool {
        phase = .preparing(String(localized: "Checking that the pointer shows"))
        let key = SetupProgress.Key.pointerSeen
        // Only a miss is kept from the probe: any change on screen (a clock, a banner) can pass it.
        if await pointerShows() == false {
            UserDefaults.standard.set(false, forKey: key)
            return fail(Self.pointerMissing)
        }
        phase = .preparing(String(localized: "Lining up the pointer"))
        switch await calibrator.run(hands: link, clock: clock) {
        case .success(let found):
            notePointerSeen()
            calibration = found
            UserDefaults.standard.set(SavedCalibration.encode(found), forKey: Self.savedCalibrationKey)
        case .failure(.noClick):
            UserDefaults.standard.set(false, forKey: key)
            return fail(String(localized: "Clicks do not arrive. Check that \(SystemPath.text(.assistiveTouch)) is on."))
        case .failure(.notFrontmost): return fail(String(localized: "The screen left \(AppName.display) while the pointer was lined up. Press again."))
        case .failure(.inputFailed): return fail(String(localized: "No answer from the board"))
        case .failure(.implausible): return fail(String(localized: "The pointer's movement could not be measured. Press again without touching the screen."))
        }
        return true
    }

    private func fail(_ text: String) -> Bool {
        phase = .idle
        note = text
        noteIsProblem = true
        return false
    }

    private func until(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = clock.now + seconds
        while !condition() {
            guard clock.now < end, !Task.isCancelled else { return false }
            await clock.sleep(0.1)
        }
        return true
    }

    private func stays(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = clock.now + seconds
        while clock.now < end {
            guard condition(), !Task.isCancelled else { return false }
            await clock.sleep(0.1)
        }
        return true
    }

    // MARK: Waiting for instructions

    private func waitForInstructions() async {
        dropBoardJobs()
        phase = .waiting
        waitEnds = waitSeconds > 0 ? Date().addingTimeInterval(Double(waitSeconds)) : nil
        note = Self.waitingNote
        keyboard.start()
        if listenToMuse, muse.paired { muse.connect() }
        var nextLookup: Double?
        while !Task.isCancelled, readiness.canWait, waitEnds.map({ $0 > Date() }) ?? true {
            guard prepared else {
                if nextLookup == nil { note = String(localized: "Waiting for the board to connect. Until then Muse can do nothing.") }
                // A BLE scan gives up after 12 s. Retry only while still waiting for instructions.
                if nextLookup.map({ clock.now >= $0 }) ?? true {
                    link.find()
                    nextLookup = clock.now + 15
                }
                await clock.sleep(0.5)
                continue
            }
            if nextLookup != nil {
                nextLookup = nil
                note = String(localized: "The board is connected. Waiting for instructions.")
            }
            if listenToMuse, muse.paired, !muse.connected { muse.connect() }
            if talker.automaticStartup { await clock.sleep(0.1); continue }
            #if DEBUG
            if prepared, await handleDebugCommandIfPresent() {
                guard !Task.isCancelled else { return }
                phase = .waiting
                continue
            }
            #endif
            if let job = board.start() {
                await handle(job)
                guard !Task.isCancelled else { return }
                phase = .waiting
                continue
            }
            if listenToBridge, bridge.connected {
                do {
                    let job = try await bridge.next(armed: true)
                    bridgeProblem = nil
                    if let job {
                        await handle(job)
                        guard !Task.isCancelled else { return }
                        phase = .waiting
                        continue
                    }
                } catch {
                    bridgeProblem = error.localizedDescription
                }
            }
            #if DEBUG
            for _ in 0..<3 {
                await clock.sleep(0.3)
                if prepared, await handleDebugCommandIfPresent() {
                    guard !Task.isCancelled else { return }
                    phase = .waiting
                    break
                }
            }
            #else
            await clock.sleep(1)
            #endif
        }
        bridgeProblem = nil
        muse.disconnect()
        keyboard.stop()
        guard !Task.isCancelled else { return }
        dropBoardJobs()
        if bridge.connected { _ = try? await bridge.next(armed: false) }
        waitEnds = nil
        note = String(localized: "The waiting time is over, so MuseDive stopped waiting.")
        await settleAfterWork()
    }

    private func handle(_ job: RelayBridge.Job) async {
        let left = Double(job.expires) - Date().timeIntervalSince1970
        let plan = job.goal == Self.batteryGoal ? Self.batteryPlan : try? PlanText.parse(job.goal)
        // 10 s: below this not even the shortest plan can finish and still report before the job expires.
        guard let plan, left > 10 else {
            await report(job, "blocked")
            return
        }
        let result = await execute(plan, source: String(localized: "Linked service"), limit: left - 4)
        await report(job, result.outcome.rawValue)
    }

    /// An instruction from the board counts only while the user has the app waiting for one. A line the board
    /// repeats is not a second instruction: it is ignored while the first is waiting or at work, and given the
    /// first one's answer afterwards.
    private func received(_ message: BoardLine.Message) {
        switch message {
        case .job(let job):
            switch board.receipt(for: job) {
            case .known: break
            case .answered(let outcome): answer(job, outcome)
            case .new:
                guard phase == .waiting, prepared, !talker.automaticStartup, listenToBoard else { answer(job, .blocked); return }
                board.add(job)
            }
        case .cancel(let id):
            if let job = board.withdraw(id) {
                answer(job, .blocked)
            } else if board.atWork?.id == id {
                // The run ends as stopped and is answered as not verified.
                executor?.cancel()
            }
        }
    }

    private func handle(_ job: BoardJob) async {
        var outcome = RunReport.Outcome.blocked
        if let plan = try? PlanText.parse(job.planText) {
            outcome = await execute(plan, source: String(localized: "Board"), limit: nil).outcome
        }
        answer(job, outcome)
    }

    /// An instruction that was not started is answered and forgotten: left in the queue it would run at the next wait.
    private func dropBoardJobs() {
        for job in board.drain() { answer(job, .blocked) }
    }

    private func answer(_ job: BoardJob, _ outcome: RunReport.Outcome) {
        board.answered(job, outcome)
        owed.append(BoardLine.done(job, outcome))
        guard answering == nil else { return }
        answering = Task { [weak self] in
            // A board that is gone is owed nothing; one that is there gets every answer, however long a plan keeps the link.
            while let self, let line = owed.first, link.hid {
                if linkIsFree {
                    owed.removeFirst()
                    try? await link.send(line)
                } else {
                    await clock.sleep(0.2)
                }
            }
            self?.owed = []
            self?.answering = nil
        }
    }

    private var linkIsFree: Bool {
        guard link.hid, !link.busy, executor == nil else { return false }
        switch phase {
        case .idle, .ready, .waiting: return true
        case .preparing, .running: return false
        }
    }

    /// Reported from its own task: a run that was cut short must still tell the agent what happened.
    private func report(_ job: RelayBridge.Job, _ state: String) async {
        let bridge = bridge
        let sent = await Task { (try? await bridge.finish(job, state: state)) != nil }.value
        note = sent ? String(localized: "Sent the result to the linked service (\(state))") : String(localized: "Could not send the result to the linked service")
    }

    // MARK: Running a plan

    func execute(_ plan: PilotPlan, source: String, limit: Double?) async -> RunReport {
        // A plan asked for by Muse while waiting runs inside the wait: afterwards it is still waiting.
        let waitingBefore = phase == .waiting
        let count = plan.steps.count
        let ran = await withRunner { runner in
            stepProgress = 1 / Double(max(1, count))
            defer { stepProgress = 0 }
            phase = .running(Self.stepText(1, of: count))
            runner.onStep = { [weak self] index in
                self?.stepProgress = Double(index + 1) / Double(max(1, count))
                self?.phase = .running(Self.stepText(index + 1, of: count))
            }
            // 25 s to get going plus 15 s per step covers the slowest path measured (searching back through an app's pages).
            let budget = min(limit ?? .infinity, min(150, 25 + 15 * Double(count)))
            let report = await runner.run(plan, deadline: clock.now + budget)
            IntentTrace.note(report.traceLine(of: count))
            // The runner's notes hold stage names, counts and positions, never text read from the screen.
            if report.outcome != .verified { for line in trace.suffix(12) { IntentTrace.note("plan| " + line) } }
            #if DEBUG
            if let failed = report.failedStep, [.labelNotFound, .notSeen, .labelAmbiguous].contains(report.reason) {
                var asked = Set<String>()
                if case .tap(let labels) = plan.steps[failed] { asked = Set(labels.map(ScreenText.fold)) }
                if case .see(let labels) = plan.steps[failed] { asked = Set(labels.map(ScreenText.fold)) }
                for line in screen.store.nearMisses(asked) { trace.append("near miss " + line) }
            }
            #endif
            return report
        }
        guard let report = ran else { return RunReport(outcome: .blocked, reason: .captureLost, failedStep: nil, steps: []) }
        if waitingBefore, case .running = phase { phase = .waiting }
        history.insert(Record(at: Date(), source: source, plan: plan, report: report), at: 0)
        if history.count > 20 { history.removeLast() }
        if report.reason == .cancelled && stopNoted { return report }
        note = report.outcome == .verified ? String(localized: "It worked (checked on screen)") : String(localized: "Stopped: \(report.reason.explanation)")
        noteIsProblem = report.outcome != .verified
        return report
    }

    /// Hands a new executor to `body` as the session's run, for a plan or for setting the phone up: a stop, a lost
    /// board, lost sharing or MuseDive brought to the front cancel it alike. nil when the session is not prepared.
    func withRunner<T>(_ body: (PlanExecutor) async -> T) async -> T? {
        guard let calibration, prepared else { return nil }
        let runner = PlanExecutor(hands: link, eyes: screen, clock: clock, calibration: calibration,
                                  policy: SafetyPolicy(allowTyping: allowTyping))
        executor = runner
        stopNoted = false
        stopCause = nil
        leftTheFront = UIApplication.shared.applicationState == .background
        trace = []
        // An answer to the board may be on its way; the run's first command must not run into it.
        _ = await until(2) { !self.link.busy }
        let began = clock.now
        runner.trace = { [weak self] line in
            guard let self else { return }
            trace.append(String(format: "%.1fs %@", clock.now - began, line))
        }
        screen.onUnsettled = runner.trace
        let result = await body(runner)
        screen.onUnsettled = nil
        executor = nil
        screen.want([])
        return result
    }

    static func stepText(_ step: Int, of count: Int) -> String { String(localized: "Step \(step)/\(count)") }
    static var waitingNote: String {
        String(localized: "Muse can see this iPhone's screen and operate it. Press “Stop” when you are finished.")
    }
    static var pointerMissing: String {
        String(localized: "The pointer is not on screen. Turn on \(SystemPath.text(.assistiveTouch)), then press again.")
    }
    private static var unmeasuredLayout: String {
        String(localized: "With these display settings (language, text size and so on) the sharing button cannot be pressed automatically yet")
    }

    /// What the home and setup screens show while a run that is not a plan goes on, and what it ended with.
    func show(running text: String) { phase = .running(text) }
    func tell(_ text: String, problem: Bool = false) {
        note = text
        noteIsProblem = problem
    }

    #if DEBUG
    private func handleDebugCommandIfPresent() async -> Bool {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let cmdURL = caches.appendingPathComponent("debug-cmd.json")
        guard let data = try? Data(contentsOf: cmdURL) else { return false }
        try? FileManager.default.removeItem(at: cmdURL)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let command = obj["command"] as? String else { return true }
        let id = (obj["id"] as? String) ?? ""
        let params = (obj["params"] as? [String: Any]) ?? [:]
        phase = .running("Debug: \(command)")
        note = "実行中: \(command)"
        let result = await controller.handle(command: command, params: params)
        let out: [String: Any] = ["id": id, "command": command, "result": result]
        if let outData = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) {
            let resURL = caches.appendingPathComponent("debug-res.json")
            try? outData.write(to: resURL, options: .atomic)
        }
        return true
    }
    #endif
}

extension RunReport.Reason {
    var explanation: String {
        switch self {
        case .ok: String(localized: "No problem")
        case .policy: String(localized: "It contains an operation that is never run, for safety")
        case .cancelled: String(localized: "Stopped on the way")
        case .deadline: String(localized: "Out of time")
        case .captureLost: String(localized: "Screen sharing stopped")
        case .inputFailed: String(localized: "No answer from the board")
        case .homeNotReached: String(localized: "Could not get back to the Home Screen")
        case .searchNotOpened: String(localized: "Could not bring up Search")
        case .appNotFound: String(localized: "The app is not in the search results")
        case .appNotOpened: String(localized: "Could not confirm that the app came up")
        case .labelNotFound: String(localized: "The given text is not on screen")
        case .labelAmbiguous: String(localized: "The given text is on screen more than once, so it is unclear which to press")
        case .pointerNotConfirmed: String(localized: "Not pressed: the pointer's position could not be confirmed")
        case .targetMoved: String(localized: "Not pressed: the screen changed just before")
        case .notSeen: String(localized: "Could not confirm the resulting screen")
        case .noEffect: String(localized: "The screen did not change after the operation")
        case .nothingChecked: String(localized: "No step (SEE) checks the result of the last operation")
        }
    }
}
#endif
