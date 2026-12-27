import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

@main
struct MoneyProofApp: App {
    @StateObject private var manager = PrankManager()

    var body: some Scene {
        WindowGroup {
            RootView(manager: manager)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    manager.handleDidEnterBackground()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    manager.handleDidBecomeActive()
                }
        }
    }
}

// MARK: - App State & Options

enum PrankState: Equatable {
    case setup
    case countdown(remaining: Int, total: Int)
    case prank
    case fakeLockScreen
}

enum PrankStyle: String, CaseIterable, Identifiable {
    case blackout = "Pure Black"
    case deadBattery = "Dead Battery"
    var id: String { rawValue }
}

enum VolumeStep: String, CaseIterable, Identifiable {
    case up = "U"
    case down = "D"

    var id: String { rawValue }
    var symbol: String { self == .up ? "↑" : "↓" }
    var label: String { self == .up ? "Up" : "Down" }
}

enum CornerZone: String, CaseIterable, Identifiable {
    case topLeft = "TL"
    case topRight = "TR"
    case bottomLeft = "BL"
    case bottomRight = "BR"

    var id: String { rawValue }
    var shortLabel: String { rawValue }
    var accessibilityName: String {
        switch self {
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }

    static func from(point: CGPoint, in size: CGSize) -> CornerZone {
        let isRight = point.x >= size.width / 2
        let isBottom = point.y >= size.height / 2
        switch (isRight, isBottom) {
        case (false, false): return .topLeft
        case (true, false): return .topRight
        case (false, true): return .bottomLeft
        case (true, true): return .bottomRight
        }
    }
}

// MARK: - Prank Manager

@MainActor
final class PrankManager: ObservableObject {
    static let availableDelays = [3, 5, 10]
    static let minSequenceLength = 2
    static let maxSequenceLength = 6
    static let defaultVolumeSequence: [VolumeStep] = [.up, .up, .down, .down]
    static let defaultCornerSequence: [CornerZone] = [.topLeft, .bottomRight, .topRight, .bottomLeft]

    private enum DefaultsKey {
        static let delay = "selectedDelay"
        static let useFakeLockScreen = "useFakeLockScreen"
        static let useProximitySensor = "useProximitySensor"
        static let style = "prankStyle"
        static let volumeSequence = "volumeSequence"
        static let cornerSequence = "cornerSequence"
    }

    @Published private(set) var state: PrankState = .setup

    @Published var selectedDelay: Int {
        didSet { UserDefaults.standard.set(selectedDelay, forKey: DefaultsKey.delay) }
    }

    @Published var useFakeLockScreen: Bool {
        didSet { UserDefaults.standard.set(useFakeLockScreen, forKey: DefaultsKey.useFakeLockScreen) }
    }

    @Published var useProximitySensor: Bool {
        didSet { UserDefaults.standard.set(useProximitySensor, forKey: DefaultsKey.useProximitySensor) }
    }

    @Published var style: PrankStyle {
        didSet { UserDefaults.standard.set(style.rawValue, forKey: DefaultsKey.style) }
    }

    @Published private(set) var volumeSequence: [VolumeStep] {
        didSet {
            let encoded = volumeSequence.map(\.rawValue).joined(separator: ",")
            UserDefaults.standard.set(encoded, forKey: DefaultsKey.volumeSequence)
        }
    }

    @Published private(set) var cornerSequence: [CornerZone] {
        didSet {
            let encoded = cornerSequence.map(\.rawValue).joined(separator: ",")
            UserDefaults.standard.set(encoded, forKey: DefaultsKey.cornerSequence)
        }
    }

    weak var volumeSlider: UISlider?

    private var savedBrightness: CGFloat = 0.5
    private var didDimBrightness = false

    private var savedVolume: Float = 0.5
    private var didAdjustVolume = false
    private let prankTargetVolume: Float = 0.5
    private var lastObservedVolume: Float = 0.5
    private var awaitingProgrammaticVolumeTarget: Float?
    private var programmaticResetExpiresAt: Date = .distantPast
    private var ignoreInitialVolumeUntil: Date = .distantPast

    private let sequenceStepTimeout: TimeInterval = 3.0
    private var volumeProgress: [VolumeStep] = []
    private var lastVolumePressAt: Date = .distantPast
    private var cornerProgress: [CornerZone] = []
    private var lastCornerTapAt: Date = .distantPast

    private var volumeObservation: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?

    private var countdownTask: Task<Void, Never>?
    private var fakeLockDismissTask: Task<Void, Never>?
    private var audioDeactivationTask: Task<Void, Never>?
    private var isDraggingFakeLockScreen = false

    private let startHaptic = UIImpactFeedbackGenerator(style: .medium)
    private let tickHaptic = UIImpactFeedbackGenerator(style: .light)

    private var activeScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }?.screen
            ?? scenes.first?.screen
    }

    init() {
        let defaults = UserDefaults.standard
        let storedDelay = defaults.integer(forKey: DefaultsKey.delay)
        self.selectedDelay = Self.availableDelays.contains(storedDelay) ? storedDelay : 3
        self.useFakeLockScreen = defaults.object(forKey: DefaultsKey.useFakeLockScreen) as? Bool ?? true
        self.useProximitySensor = defaults.object(forKey: DefaultsKey.useProximitySensor) as? Bool ?? true
        self.style = PrankStyle(rawValue: defaults.string(forKey: DefaultsKey.style) ?? "") ?? .blackout

        if let rawVolume = defaults.string(forKey: DefaultsKey.volumeSequence) {
            let parsed = rawVolume.split(separator: ",").compactMap { VolumeStep(rawValue: String($0)) }
            self.volumeSequence = parsed.count >= Self.minSequenceLength ? Array(parsed.prefix(Self.maxSequenceLength)) : Self.defaultVolumeSequence
        } else {
            self.volumeSequence = Self.defaultVolumeSequence
        }

        if let rawCorners = defaults.string(forKey: DefaultsKey.cornerSequence) {
            let parsed = rawCorners.split(separator: ",").compactMap { CornerZone(rawValue: String($0)) }
            self.cornerSequence = parsed.count >= Self.minSequenceLength ? Array(parsed.prefix(Self.maxSequenceLength)) : Self.defaultCornerSequence
        } else {
            self.cornerSequence = Self.defaultCornerSequence
        }
    }

    // MARK: - Secret Code Editing

    func appendVolumeStep(_ step: VolumeStep) {
        guard volumeSequence.count < Self.maxSequenceLength else { return }
        volumeSequence.append(step)
    }

    func removeLastVolumeStep() {
        guard volumeSequence.count > Self.minSequenceLength else { return }
        volumeSequence.removeLast()
    }

    func resetVolumeSequence() {
        volumeSequence = Self.defaultVolumeSequence
    }

    func appendCornerStep(_ corner: CornerZone) {
        guard cornerSequence.count < Self.maxSequenceLength else { return }
        cornerSequence.append(corner)
    }

    func removeLastCornerStep() {
        guard cornerSequence.count > Self.minSequenceLength else { return }
        cornerSequence.removeLast()
    }

    func resetCornerSequence() {
        cornerSequence = Self.defaultCornerSequence
    }

    // MARK: - Flow Controls

    func startCountdown() {
        cancelAllTasks()

        let total = max(1, selectedDelay)
        startHaptic.prepare()
        tickHaptic.prepare()
        startHaptic.impactOccurred()

        state = .countdown(remaining: total, total: total)

        countdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: total - 1, through: 0, by: -1) {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard let self else { return }
                if remaining == 0 {
                    self.activatePrank()
                } else {
                    self.state = .countdown(remaining: remaining, total: total)
                    self.tickHaptic.impactOccurred(intensity: 0.45)
                }
            }
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        if case .countdown = state {
            state = .setup
        }
    }

    func activatePrank() {
        cancelAllTasks()
        resetSecretProgress()

        dimBrightness()
        UIApplication.shared.isIdleTimerDisabled = true
        if useProximitySensor {
            UIDevice.current.isProximityMonitoringEnabled = true
        }
        setupAudioSessionAndObserver()

        state = .prank
    }

    func exitPrank() {
        guard state == .prank else { return }

        resetSecretProgress()
        teardownObserverAndRestoreVolume()
        restoreBrightnessIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = false
        UIDevice.current.isProximityMonitoringEnabled = false

        if useFakeLockScreen {
            state = .fakeLockScreen
            scheduleFakeLockAutoDismiss()
        } else {
            state = .setup
        }
    }

    func registerCornerTap(_ corner: CornerZone) {
        guard state == .prank, cornerSequence.count >= Self.minSequenceLength else { return }

        let now = Date()
        if now.timeIntervalSince(lastCornerTapAt) > sequenceStepTimeout {
            cornerProgress.removeAll()
        }
        lastCornerTapAt = now

        cornerProgress.append(corner)
        if cornerProgress.count > cornerSequence.count {
            cornerProgress.removeFirst(cornerProgress.count - cornerSequence.count)
        }

        if cornerProgress == cornerSequence {
            exitPrank()
        }
    }

    func setFakeLockScreenDragging(_ isDragging: Bool) {
        isDraggingFakeLockScreen = isDragging
        if isDragging {
            fakeLockDismissTask?.cancel()
            fakeLockDismissTask = nil
        } else if state == .fakeLockScreen {
            scheduleFakeLockAutoDismiss()
        }
    }

    func dismissFakeLockScreen() {
        fakeLockDismissTask?.cancel()
        fakeLockDismissTask = nil
        isDraggingFakeLockScreen = false
        guard state == .fakeLockScreen else { return }
        withAnimation(.easeOut(duration: 0.25)) {
            state = .setup
        }
    }

    // MARK: - Lifecycle Handling

    func handleDidEnterBackground() {
        if case .countdown = state {
            cancelCountdown()
        } else if state == .prank {
            restoreBrightnessIfNeeded()
            UIApplication.shared.isIdleTimerDisabled = false
            UIDevice.current.isProximityMonitoringEnabled = false
        }
    }

    func handleDidBecomeActive() {
        if state == .prank {
            resetSecretProgress()
            dimBrightness(captureOnlyIfNonZero: true)
            UIApplication.shared.isIdleTimerDisabled = true
            if useProximitySensor {
                UIDevice.current.isProximityMonitoringEnabled = true
            }
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    // MARK: - Brightness & Tasks

    private func resetSecretProgress() {
        volumeProgress.removeAll()
        lastVolumePressAt = .distantPast
        cornerProgress.removeAll()
        lastCornerTapAt = .distantPast
    }

    private func dimBrightness(captureOnlyIfNonZero: Bool = false) {
        guard let screen = activeScreen else { return }
        if !didDimBrightness {
            if !captureOnlyIfNonZero || screen.brightness > 0.01 {
                savedBrightness = screen.brightness
            }
        }
        screen.brightness = 0.0
        didDimBrightness = true
    }

    private func restoreBrightnessIfNeeded() {
        guard didDimBrightness else { return }
        activeScreen?.brightness = savedBrightness
        didDimBrightness = false
    }

    private func scheduleFakeLockAutoDismiss() {
        fakeLockDismissTask?.cancel()
        fakeLockDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(2.5))
            } catch {
                return
            }
            guard let self, self.state == .fakeLockScreen, !self.isDraggingFakeLockScreen else { return }
            self.dismissFakeLockScreen()
        }
    }

    private func cancelAllTasks() {
        countdownTask?.cancel()
        countdownTask = nil
        fakeLockDismissTask?.cancel()
        fakeLockDismissTask = nil
        audioDeactivationTask?.cancel()
        audioDeactivationTask = nil
    }

    // MARK: - Volume Sequence Detection

    private func setupAudioSessionAndObserver() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            print("AudioSession activation failed: \(error.localizedDescription)")
        }

        savedVolume = session.outputVolume
        lastObservedVolume = savedVolume
        awaitingProgrammaticVolumeTarget = nil
        ignoreInitialVolumeUntil = .distantPast

        if volumeSlider != nil {
            didAdjustVolume = true
            if abs(savedVolume - prankTargetVolume) >= 0.01 {
                recenterVolumeToMidpoint(initialDelay: 0.35)
            }
        }

        volumeObservation?.invalidate()
        volumeObservation = session.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            let oldVal = change.oldValue
            let newVal = change.newValue
            Task { @MainActor [weak self] in
                self?.handleVolumeChange(oldValue: oldVal, newValue: newVal)
            }
        }

        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self,
                      self.state == .prank,
                      let rawType,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .ended
                else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
            }
        }
    }

    private func recenterVolumeToMidpoint(initialDelay: TimeInterval = 0.0) {
        let now = Date()
        awaitingProgrammaticVolumeTarget = prankTargetVolume
        programmaticResetExpiresAt = now.addingTimeInterval(0.9)
        if initialDelay > 0 {
            ignoreInitialVolumeUntil = now.addingTimeInterval(initialDelay)
        }
        setSystemVolume(prankTargetVolume)
        lastObservedVolume = prankTargetVolume
    }

    private func handleVolumeChange(oldValue: Float?, newValue: Float?) {
        guard state == .prank, let newVol = newValue else { return }

        let now = Date()
        if let target = awaitingProgrammaticVolumeTarget {
            if now < programmaticResetExpiresAt && abs(newVol - target) < 0.01 {
                awaitingProgrammaticVolumeTarget = nil
                lastObservedVolume = newVol
                return
            }
            if now >= programmaticResetExpiresAt {
                awaitingProgrammaticVolumeTarget = nil
            }
        }

        if now < ignoreInitialVolumeUntil {
            lastObservedVolume = newVol
            return
        }

        let previousVol = oldValue ?? lastObservedVolume
        lastObservedVolume = newVol

        let delta = newVol - previousVol
        guard abs(delta) > 0.005 else { return }

        let step: VolumeStep = delta > 0 ? .up : .down
        registerVolumeStep(step, at: now)

        // Keep volume away from 0% and 100% so repeated Up/Down sequences always register.
        if state == .prank && volumeSlider != nil && (newVol <= 0.15 || newVol >= 0.85) {
            recenterVolumeToMidpoint()
        }
    }

    private func registerVolumeStep(_ step: VolumeStep, at now: Date) {
        guard volumeSequence.count >= Self.minSequenceLength else { return }

        if now.timeIntervalSince(lastVolumePressAt) > sequenceStepTimeout {
            volumeProgress.removeAll()
        }
        lastVolumePressAt = now

        volumeProgress.append(step)
        if volumeProgress.count > volumeSequence.count {
            volumeProgress.removeFirst(volumeProgress.count - volumeSequence.count)
        }

        if volumeProgress == volumeSequence {
            exitPrank()
        }
    }

    private func teardownObserverAndRestoreVolume() {
        volumeObservation?.invalidate()
        volumeObservation = nil
        awaitingProgrammaticVolumeTarget = nil

        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }

        // Restore volume while AVAudioSession is still active so the HUD stays hidden.
        if didAdjustVolume {
            setSystemVolume(savedVolume)
            didAdjustVolume = false
        }

        audioDeactivationTask?.cancel()
        audioDeactivationTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            guard let self, self.state != .prank else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func setSystemVolume(_ value: Float) {
        let clamped = min(max(value, 0.0), 1.0)
        volumeSlider?.setValue(clamped, animated: false)
        volumeSlider?.sendActions(for: .valueChanged)
    }
}

// MARK: - Root View

struct RootView: View {
    @ObservedObject var manager: PrankManager

    var body: some View {
        ZStack {
            // Kept mounted at alpha 0.01 inside VolumeContainerView to adjust volume without the system HUD.
            HiddenVolumeView { slider in
                manager.volumeSlider = slider
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)

            switch manager.state {
            case .setup:
                SetupView(manager: manager)

            case .countdown(let remaining, let total):
                CountdownView(seconds: remaining, totalSeconds: total) {
                    manager.cancelCountdown()
                }

            case .prank:
                PrankBlackoutView(
                    style: manager.style,
                    onCornerTap: { manager.registerCornerTap($0) },
                    onFallbackExit: { manager.exitPrank() }
                )

            case .fakeLockScreen:
                FakeLockScreenView(
                    onDragChanged: { manager.setFakeLockScreenDragging($0) },
                    onDismiss: { manager.dismissFakeLockScreen() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(manager.state == .prank || manager.state == .fakeLockScreen)
        .persistentSystemOverlays(manager.state == .prank ? .hidden : .automatic)
        .defersSystemGestures(on: manager.state == .prank ? .all : [])
    }
}

// MARK: - State 1: Setup Screen

struct SetupView: View {
    @ObservedObject var manager: PrankManager

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.slash")
                        .font(.system(size: 52))
                        .foregroundStyle(.red)
                    Text("Money Proof")
                        .font(.largeTitle.bold())
                    Text("Simulates a dead, unresponsive screen")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 28)

                // Prank options
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Activation Delay")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)

                        Picker("Delay", selection: $manager.selectedDelay) {
                            ForEach(PrankManager.availableDelays, id: \.self) { sec in
                                Text("\(sec)s").tag(sec)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Screen Style")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)

                        Picker("Style", selection: $manager.style) {
                            ForEach(PrankStyle.allCases) { style in
                                Text(style.rawValue).tag(style)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Divider()

                    Toggle("Show Fake Lock Screen on Exit", isOn: $manager.useFakeLockScreen)
                        .font(.subheadline)

                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Proximity Sensor Blackout", isOn: $manager.useProximitySensor)
                            .font(.subheadline)
                        Text("When covered or face-down, iOS turns the display completely off and blocks touch until uncovered.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                // Secret exit codes
                SecretCodesCard(manager: manager)

                Button {
                    manager.startCountdown()
                } label: {
                    Text("Start Prank")
                        .font(.title3.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                        .background(Color.red)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                VStack(spacing: 6) {
                    Text("How to Exit (Either Code Works)")
                        .font(.footnote.bold())
                        .foregroundStyle(.primary)

                    Text("Enter your volume sequence OR corner tap code within 3s per step. No feedback plays during prank mode.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Backup: 3-finger triple-tap anywhere.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.bottom, 24)
            }
            .padding(.horizontal, 20)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }
}

private struct SecretCodesCard: View {
    @ObservedObject var manager: PrankManager

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Secret Exit Codes")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            // Volume sequence editor
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Volume Sequence", systemImage: "speaker.wave.2")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Reset") { manager.resetVolumeSequence() }
                        .font(.caption)
                }

                HStack(spacing: 6) {
                    ForEach(Array(manager.volumeSequence.enumerated()), id: \.offset) { _, step in
                        Text("\(step.symbol) \(step.label)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.18))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    Button {
                        manager.appendVolumeStep(.up)
                    } label: {
                        Label("Up", systemImage: "plus")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.tertiarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(manager.volumeSequence.count >= PrankManager.maxSequenceLength)

                    Button {
                        manager.appendVolumeStep(.down)
                    } label: {
                        Label("Down", systemImage: "minus")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.tertiarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(manager.volumeSequence.count >= PrankManager.maxSequenceLength)

                    Button {
                        manager.removeLastVolumeStep()
                    } label: {
                        Image(systemName: "delete.left")
                            .font(.caption.bold())
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color(.tertiarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(manager.volumeSequence.count <= PrankManager.minSequenceLength)
                }
                .foregroundStyle(.primary)
            }

            Divider()

            // Corner tap sequence editor
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Corner Tap Code", systemImage: "square.grid.2x2")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Reset") { manager.resetCornerSequence() }
                        .font(.caption)
                }

                HStack(spacing: 4) {
                    ForEach(Array(manager.cornerSequence.enumerated()), id: \.offset) { index, corner in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        Text(corner.shortLabel)
                            .font(.caption2.bold())
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.red.opacity(0.18))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                    Spacer()
                }

                HStack(spacing: 12) {
                    VStack(spacing: 6) {
                        HStack(spacing: 6) {
                            cornerPadButton(.topLeft)
                            cornerPadButton(.topRight)
                        }
                        HStack(spacing: 6) {
                            cornerPadButton(.bottomLeft)
                            cornerPadButton(.bottomRight)
                        }
                    }

                    Button {
                        manager.removeLastCornerStep()
                    } label: {
                        Image(systemName: "delete.left")
                            .font(.subheadline.bold())
                            .frame(width: 44, height: 74)
                            .background(Color(.tertiarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .foregroundStyle(.primary)
                    .disabled(manager.cornerSequence.count <= PrankManager.minSequenceLength)
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func cornerPadButton(_ corner: CornerZone) -> some View {
        Button {
            manager.appendCornerStep(corner)
        } label: {
            Text(corner.shortLabel)
                .font(.caption.bold())
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(Color(.tertiarySystemBackground))
                .foregroundStyle(.primary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .accessibilityLabel(corner.accessibilityName)
        .disabled(manager.cornerSequence.count >= PrankManager.maxSequenceLength)
    }
}

// MARK: - Countdown View

struct CountdownView: View {
    let seconds: Int
    let totalSeconds: Int
    let onCancel: () -> Void

    @State private var ringProgress: CGFloat = 1.0

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            Text("Put the phone down...")
                .font(.headline)
                .foregroundStyle(.secondary)

            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: ringProgress)
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(seconds)")
                    .font(.system(size: 84, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
            .frame(width: 200, height: 200)

            Spacer()

            Button("Cancel", role: .cancel, action: onCancel)
                .font(.headline)
                .padding(.horizontal, 32)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            withAnimation(.linear(duration: Double(max(1, totalSeconds)))) {
                ringProgress = 0.0
            }
        }
    }
}

// MARK: - State 2: Blackout Prank Screen

struct PrankBlackoutView: View {
    let style: PrankStyle
    let onCornerTap: (CornerZone) -> Void
    let onFallbackExit: () -> Void

    @State private var showDeadBattery = false
    @State private var hideBatteryTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if style == .deadBattery {
                VStack(spacing: 10) {
                    Image(systemName: "battery.0")
                        .font(.system(size: 64, weight: .ultraLight))
                        .foregroundStyle(.red)
                    Image(systemName: "bolt.fill")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .opacity(showDeadBattery ? 0.35 : 0.0)
                .allowsHitTesting(false)
            }

            PrankTouchOverlay(
                onFallbackExit: onFallbackExit,
                onCornerTap: { corner in
                    onCornerTap(corner)
                    if style == .deadBattery {
                        flashDeadBattery()
                    }
                }
            )
            .ignoresSafeArea()
        }
        .onDisappear {
            hideBatteryTask?.cancel()
            hideBatteryTask = nil
        }
    }

    private func flashDeadBattery() {
        hideBatteryTask?.cancel()
        withAnimation(.easeIn(duration: 0.15)) {
            showDeadBattery = true
        }
        hideBatteryTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1400))
            } catch {
                return
            }
            withAnimation(.easeOut(duration: 0.4)) {
                showDeadBattery = false
            }
        }
    }
}

// MARK: - State 3: Fake Lock Screen

struct FakeLockScreenView: View {
    let onDragChanged: (Bool) -> Void
    let onDismiss: () -> Void

    @State private var dragOffset: CGFloat = 0

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.09, blue: 0.17), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            TimelineView(.everyMinute) { context in
                VStack {
                    Image(systemName: "lock.fill")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.top, 50)

                    Text(context.date, format: .dateTime.weekday(.wide).month(.wide).day())
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.top, 4)

                    Text(context.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute(.twoDigits))
                        .font(.system(size: 86, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.95))

                    Spacer()

                    HStack {
                        LockScreenQuickButton(systemName: "flashlight.off.fill")
                        Spacer()
                        LockScreenQuickButton(systemName: "camera.fill")
                    }
                    .padding(.horizontal, 40)
                    .padding(.bottom, 12)

                    Text("Swipe up to open")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.bottom, 10)

                    Capsule()
                        .fill(.white.opacity(0.6))
                        .frame(width: 134, height: 5)
                        .padding(.bottom, 8)
                }
            }
        }
        .offset(y: min(0, dragOffset))
        .gesture(
            DragGesture(minimumDistance: 12)
                .onChanged { value in
                    onDragChanged(true)
                    dragOffset = value.translation.height
                }
                .onEnded { value in
                    onDragChanged(false)
                    if value.translation.height < -80 || value.predictedEndTranslation.height < -140 {
                        onDismiss()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                            dragOffset = 0
                        }
                    }
                }
        )
    }
}

private struct LockScreenQuickButton: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.title3)
            .foregroundStyle(.white)
            .frame(width: 50, height: 50)
            .background(.ultraThinMaterial, in: Circle())
            .opacity(0.85)
    }
}

// MARK: - UIKit Helpers

/// Keeps an active, nearly invisible MPVolumeView in the view hierarchy so volume changes suppress the system HUD.
struct HiddenVolumeView: UIViewRepresentable {
    let onSliderReady: (UISlider) -> Void

    func makeUIView(context: Context) -> VolumeContainerView {
        let view = VolumeContainerView()
        view.onSliderReady = onSliderReady
        return view
    }

    func updateUIView(_ uiView: VolumeContainerView, context: Context) {
        uiView.onSliderReady = onSliderReady
        uiView.reportSliderIfNeeded()
    }
}

final class VolumeContainerView: MPVolumeView {
    var onSliderReady: ((UISlider) -> Void)?
    private weak var reportedSlider: UISlider?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        alpha = 0.01
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportSliderIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportSliderIfNeeded()
    }

    func reportSliderIfNeeded() {
        guard reportedSlider == nil, let slider = findSlider(in: self) else { return }
        reportedSlider = slider
        let callback = onSliderReady
        DispatchQueue.main.async {
            callback?(slider)
        }
    }

    private func findSlider(in view: UIView) -> UISlider? {
        if let slider = view as? UISlider { return slider }
        for subview in view.subviews {
            if let found = findSlider(in: subview) { return found }
        }
        return nil
    }
}

/// Swallows touches, maps single taps to invisible screen corners, and detects the 3-finger triple-tap backup exit.
struct PrankTouchOverlay: UIViewRepresentable {
    let onFallbackExit: () -> Void
    let onCornerTap: (CornerZone) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = true
        view.isMultipleTouchEnabled = true

        let fallbackTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleFallbackExit)
        )
        fallbackTap.numberOfTouchesRequired = 3
        fallbackTap.numberOfTapsRequired = 3
        view.addGestureRecognizer(fallbackTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTouchesRequired = 1
        singleTap.numberOfTapsRequired = 1
        view.addGestureRecognizer(singleTap)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onFallbackExit = onFallbackExit
        context.coordinator.onCornerTap = onCornerTap
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onFallbackExit: onFallbackExit, onCornerTap: onCornerTap)
    }

    final class Coordinator: NSObject {
        var onFallbackExit: () -> Void
        var onCornerTap: (CornerZone) -> Void

        init(onFallbackExit: @escaping () -> Void, onCornerTap: @escaping (CornerZone) -> Void) {
            self.onFallbackExit = onFallbackExit
            self.onCornerTap = onCornerTap
        }

        @objc func handleFallbackExit() {
            onFallbackExit()
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view else { return }
            let location = gesture.location(in: view)
            let corner = CornerZone.from(point: location, in: view.bounds.size)
            onCornerTap(corner)
        }
    }
}
