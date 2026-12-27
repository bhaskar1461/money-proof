import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

@main
struct ScreenPrankApp: App {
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

// MARK: - Prank Manager

@MainActor
final class PrankManager: ObservableObject {
    static let availableDelays = [3, 5, 10]

    private enum DefaultsKey {
        static let delay = "selectedDelay"
        static let useFakeLockScreen = "useFakeLockScreen"
        static let style = "prankStyle"
    }

    @Published private(set) var state: PrankState = .setup

    @Published var selectedDelay: Int {
        didSet { UserDefaults.standard.set(selectedDelay, forKey: DefaultsKey.delay) }
    }

    @Published var useFakeLockScreen: Bool {
        didSet { UserDefaults.standard.set(useFakeLockScreen, forKey: DefaultsKey.useFakeLockScreen) }
    }

    @Published var style: PrankStyle {
        didSet { UserDefaults.standard.set(style.rawValue, forKey: DefaultsKey.style) }
    }

    weak var volumeSlider: UISlider?

    private var savedBrightness: CGFloat = 0.5
    private var didDimBrightness = false

    private var savedVolume: Float = 0.5
    private var didAdjustVolume = false
    private let prankTargetVolume: Float = 0.5
    private var lastObservedVolume: Float = 0.5
    private var didFinishInitialReset = false
    private var ignoreAllVolumeUntil: Date = .distantPast
    private var ignoreTargetVolumeUntil: Date = .distantPast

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
        self.style = PrankStyle(rawValue: defaults.string(forKey: DefaultsKey.style) ?? "") ?? .blackout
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
        countdownTask?.cancel()
        countdownTask = nil
        fakeLockDismissTask?.cancel()
        fakeLockDismissTask = nil
        audioDeactivationTask?.cancel()
        audioDeactivationTask = nil

        dimBrightness()
        UIApplication.shared.isIdleTimerDisabled = true
        setupAudioSessionAndObserver()

        state = .prank
    }

    func exitPrank() {
        guard state == .prank else { return }

        teardownObserverAndRestoreVolume()
        restoreBrightnessIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = false

        if useFakeLockScreen {
            state = .fakeLockScreen
            scheduleFakeLockAutoDismiss()
        } else {
            state = .setup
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
            // Prevent leaving the device stuck at 0% brightness outside the app.
            restoreBrightnessIfNeeded()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func handleDidBecomeActive() {
        if state == .prank {
            dimBrightness(captureOnlyIfNonZero: true)
            UIApplication.shared.isIdleTimerDisabled = true
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    // MARK: - Brightness & Tasks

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

    // MARK: - Volume Detection (Single Volume Down Press)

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
        didFinishInitialReset = abs(savedVolume - prankTargetVolume) < 0.01

        let now = Date()
        ignoreAllVolumeUntil = now.addingTimeInterval(0.45)
        ignoreTargetVolumeUntil = now.addingTimeInterval(1.2)

        if volumeSlider != nil {
            didAdjustVolume = true
            setSystemVolume(prankTargetVolume)
            lastObservedVolume = prankTargetVolume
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

    private func handleVolumeChange(oldValue: Float?, newValue: Float?) {
        guard state == .prank, let newVol = newValue else { return }

        let now = Date()
        if abs(newVol - prankTargetVolume) < 0.01 && !didFinishInitialReset {
            didFinishInitialReset = true
            lastObservedVolume = newVol
            return
        }
        if now < ignoreAllVolumeUntil {
            lastObservedVolume = newVol
            return
        }
        if now < ignoreTargetVolumeUntil && !didFinishInitialReset && abs(newVol - prankTargetVolume) < 0.01 {
            lastObservedVolume = newVol
            return
        }

        let previousVol = oldValue ?? lastObservedVolume
        lastObservedVolume = newVol

        if newVol < previousVol - 0.005 {
            exitPrank()
        }
    }

    private func teardownObserverAndRestoreVolume() {
        volumeObservation?.invalidate()
        volumeObservation = nil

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
                PrankBlackoutView(style: manager.style) {
                    manager.exitPrank()
                }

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
            VStack(spacing: 28) {
                VStack(spacing: 8) {
                    Image(systemName: "iphone.slash")
                        .font(.system(size: 56))
                        .foregroundStyle(.red)
                    Text("ScreenPrank")
                        .font(.largeTitle.bold())
                    Text("Simulates a dead, unresponsive screen")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 40)

                VStack(spacing: 18) {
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
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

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

                VStack(spacing: 8) {
                    Text("How to Exit Prank Mode")
                        .font(.footnote.bold())
                        .foregroundStyle(.primary)

                    HStack(spacing: 6) {
                        Image(systemName: "speaker.wave.2")
                        Text("Press Volume Down once to restore.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                    HStack(spacing: 6) {
                        Image(systemName: "hand.tap")
                        Text("Backup: 3-finger double-tap anywhere.")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .padding(.horizontal, 24)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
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
                onSingleTap: style == .deadBattery ? flashDeadBattery : nil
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

/// Swallows touches, detects the 3-finger double-tap fallback, and optionally reports single taps.
struct PrankTouchOverlay: UIViewRepresentable {
    let onFallbackExit: () -> Void
    let onSingleTap: (() -> Void)?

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
        fallbackTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(fallbackTap)

        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap)
        )
        singleTap.numberOfTouchesRequired = 1
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: fallbackTap)
        view.addGestureRecognizer(singleTap)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onFallbackExit = onFallbackExit
        context.coordinator.onSingleTap = onSingleTap
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onFallbackExit: onFallbackExit, onSingleTap: onSingleTap)
    }

    final class Coordinator: NSObject {
        var onFallbackExit: () -> Void
        var onSingleTap: (() -> Void)?

        init(onFallbackExit: @escaping () -> Void, onSingleTap: (() -> Void)?) {
            self.onFallbackExit = onFallbackExit
            self.onSingleTap = onSingleTap
        }

        @objc func handleFallbackExit() { onFallbackExit() }
        @objc func handleSingleTap() { onSingleTap?() }
    }
}
```