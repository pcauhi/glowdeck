import AppKit
import Combine
import Foundation

/// Which lights a control applies to.
public enum Target: Codable, Hashable, Sendable {
    case all
    case room(UUID)
    case device(String)
}

/// Owns every device, its desired state, the effect render loop, sleep/wake handling and persistence.
@MainActor
public final class LightManager: ObservableObject {
    @Published public private(set) var devices: [LightDevice] = []
    @Published public private(set) var pairings: [Pairing] = []
    @Published public private(set) var states: [String: LightState] = [:]
    @Published public var rooms: [Room] = [] { didSet { save() } }
    @Published public var target: Target = .all { didSet { save() } }
    @Published public var followDisplaySleep = true { didSet { save(); reapplyAll() } }
    /// Master switch from the menu bar.
    @Published public var masterPower = true { didSet { save(); reapplyAll() } }
    /// Live colours per device for previews (updated ~10×/s). Observe this, not the manager, in preview views.
    public let previews = PreviewStore()
    @Published public private(set) var displaysAsleep = false
    @Published public private(set) var customNames: [String: String] = [:]

    /// State used for lights we haven't seen before and for an empty target.
    public private(set) var lastUsed = LightState()

    private let providers: [DeviceProvider]
    private let renderQueue = DispatchQueue(label: "glowdeck.render", qos: .userInteractive)
    private var renderTimer: DispatchSourceTimer?
    /// The render timer only runs while some light shows an effect we stream; otherwise it's suspended.
    private var renderTimerRunning = false
    private var healthTimer: Timer?
    private var healthTicks = 0
    private var observers: [NSObjectProtocol] = []
    private var saveWork: DispatchWorkItem?
    /// True while `load()` assigns stored values, so the property observers don't save or re-apply half-loaded state.
    private var isLoading = false
    /// Lights the render loop leaves alone for a moment (identify blink).
    private var paused = Set<String>()

    /// What the render loop needs from a device, copied on the main thread so `tick` never reads
    /// device metadata that drivers change elsewhere.
    private struct RenderDevice {
        let device: LightDevice
        let id: String
        let ledCount: Int
        let maxFPS: Double
        let perLED: Bool
    }

    // Render-thread copies (only touched on renderQueue).
    private nonisolated(unsafe) var rDevices: [RenderDevice] = []
    private nonisolated(unsafe) var rStates: [String: LightState] = [:]
    private nonisolated(unsafe) var rActive = true
    private nonisolated(unsafe) var rPhase: [String: Double] = [:]
    private nonisolated(unsafe) var rLastSent: [String: TimeInterval] = [:]
    private nonisolated(unsafe) var rLastPreview: TimeInterval = 0
    private nonisolated(unsafe) var rLastTick = ProcessInfo.processInfo.systemUptime

    /// "state" normally, "demo-state" in demo mode.
    public nonisolated(unsafe) static var storeName = "state"

    public static var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Glowdeck", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(storeName).json")
    }

    public init(providers: [DeviceProvider]? = nil) {
        self.providers = providers ?? [
            RobobloqProvider(), WLEDProvider(), HueProvider(), LIFXProvider(), WiZProvider(),
            GoveeProvider(), YeelightProvider(), ElgatoProvider(), NanoleafProvider(), HomeAssistantProvider(),
        ]
        load()
    }

    deinit {
        // libdispatch traps when a suspended or never-activated source is released.
        if let t = renderTimer {
            t.cancel()
            if !renderTimerRunning { t.resume() }
        }
    }

    // MARK: - Lifecycle

    public func start() {
        let ctx = ProviderContext(
            found: { [weak self] d in Task { @MainActor in self?.add(d) } },
            needsPairing: { [weak self] p in Task { @MainActor in self?.addPairing(p) } },
            paired: { [weak self] id in Task { @MainActor in self?.pairings.removeAll { $0.id == id } } })
        for p in providers { p.start(ctx) }

        let t = DispatchSource.makeTimerSource(queue: renderQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(4))
        t.setEventHandler { [weak self] in self?.tick() }
        renderTimer = t  // resumed by syncRender when an effect needs it

        healthTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.healthTick() }
        }
        // Re-scan the network now and then so lights that join later show up. While a light is offline, look
        // harder (restart Bonjour) so one that came back at a new address (DHCP) is found again.
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let offline = self.devices.contains { !$0.isReachable }
                self.providers.forEach { offline ? $0.rescan() : $0.scan() }
            }
        }
        observeSleep()
        syncRender()
    }

    /// Every 10 s normally; every 60 s while the lights are off anyway (displays asleep, master off).
    private func healthTick() {
        healthTicks += 1
        guard (masterPower && !displaysAsleep) || healthTicks % 6 == 0 else { return }
        devices.forEach { $0.healthCheck() }
    }

    /// Look for lights again (Scan button, wake): re-broadcasts and restarts Bonjour browsing.
    public func scan() {
        providers.forEach { $0.rescan() }
    }

    private func observeSleep() {
        let nc = NSWorkspace.shared.notificationCenter
        let sleep: (Notification) -> Void = { [weak self] _ in Task { @MainActor in self?.setDisplaysAsleep(true) } }
        let wake: (Notification) -> Void = { [weak self] _ in Task { @MainActor in self?.setDisplaysAsleep(false) } }
        // The Mac can wake with the displays still off (dark wake, Power Nap, a network wake). Only call that
        // "displays awake" if the display really is; screensDidWake follows when it lights up.
        let systemWake: (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                if CGDisplayIsAsleep(CGMainDisplayID()) == 0 { self?.setDisplaysAsleep(false) }
            }
        }
        observers += [
            nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: sleep),
            nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: sleep),
            nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: wake),
            nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: systemWake),
        ]
    }

    private func setDisplaysAsleep(_ asleep: Bool) {
        guard asleep != displaysAsleep else { return }
        displaysAsleep = asleep
        if asleep {
            reapplyAll()
        } else {
            // USB hubs in monitors and Wi-Fi bulbs take a moment to come back; check, then re-apply a few times.
            devices.forEach { $0.healthCheck() }
            for delay in [0.5, 3.0, 10.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.reapplyAll() }
            }
            scan()
        }
    }

    // MARK: - Devices

    private func add(_ d: LightDevice) {
        // Both are called on the main thread (see LightDevice.updateMetadata / setReachable).
        d.onChange = { [weak self] in
            MainActor.assumeIsolated {
                self?.objectWillChange.send()
                self?.syncRender()
            }
        }
        d.onNeedsReapply = { [weak self, weak d] in
            MainActor.assumeIsolated { if let d { self?.apply(to: d) } }
        }
        if let i = devices.firstIndex(where: { $0.id == d.id }) {
            // Same light, new handle (USB re-plug / KVM switch / new IP address). The old one goes quiet.
            devices[i].onChange = nil
            devices[i].onNeedsReapply = nil
            devices[i] = d
        } else {
            devices.append(d)
        }
        if states[d.id] == nil { states[d.id] = lastUsed }
        syncRender()
        apply(to: d)
    }

    private func addPairing(_ p: Pairing) {
        guard !pairings.contains(where: { $0.id == p.id }) else { return }
        pairings.append(p)
    }

    public func displayName(_ d: LightDevice) -> String { customNames[d.id] ?? d.name }

    public func rename(_ d: LightDevice, to name: String) {
        customNames[d.id] = name.isEmpty ? nil : name
        save()
    }

    public func devices(in target: Target) -> [LightDevice] {
        switch target {
        case .all: return devices
        case .device(let id): return devices.filter { $0.id == id }
        case .room(let rid):
            let ids = rooms.first { $0.id == rid }?.deviceIDs ?? []
            return devices.filter { ids.contains($0.id) }
        }
    }

    public func room(of d: LightDevice) -> Room? { rooms.first { $0.deviceIDs.contains(d.id) } }

    /// Remove a room; anything targeting it falls back to all lights.
    public func deleteRoom(_ id: UUID) {
        if target == .room(id) { target = .all }
        rooms.removeAll { $0.id == id }
    }

    /// Drop a light (usually an offline one) and everything remembered about it.
    /// It comes back as a new light if it's discovered again.
    public func forget(_ d: LightDevice) {
        d.onChange = nil
        d.onNeedsReapply = nil
        devices.removeAll { $0.id == d.id }
        states[d.id] = nil
        customNames[d.id] = nil
        for i in rooms.indices { rooms[i].deviceIDs.removeAll { $0 == d.id } }
        if target == .device(d.id) { target = .all }
        syncRender()
        save()
    }

    public func move(_ d: LightDevice, to room: Room?) {
        for i in rooms.indices { rooms[i].deviceIDs.removeAll { $0 == d.id } }
        if let room, let i = rooms.firstIndex(where: { $0.id == room.id }) { rooms[i].deviceIDs.append(d.id) }
    }

    // MARK: - State

    /// The state shown in the controls for a target (its first light, or the last used one).
    public func state(for target: Target) -> LightState {
        devices(in: target).first.flatMap { states[$0.id] } ?? lastUsed
    }

    public func state(of d: LightDevice) -> LightState { states[d.id] ?? lastUsed }

    /// Change the state of every light in `target` and push it to the hardware.
    public func update(_ target: Target? = nil, _ change: (inout LightState) -> Void) {
        let list = devices(in: target ?? self.target)
        var template = state(for: target ?? self.target)
        change(&template)
        lastUsed = template
        for d in list {
            var s = states[d.id] ?? lastUsed
            let before = s
            change(&s)
            states[d.id] = s
            if s != before { apply(to: d, previous: before) }
        }
        if !masterPower, template.power { masterPower = true }
        syncRender()
        save()
    }

    public func apply(theme: Theme, to target: Target? = nil) {
        update(target) { s in
            s = theme.state
            s.power = true
        }
    }

    public func reapplyAll() {
        guard !isLoading else { return }
        syncRender()
        devices.forEach { apply(to: $0) }
    }

    /// Push one light's whole state to the hardware again.
    public func reapply(_ d: LightDevice) {
        apply(to: d)
    }

    /// Blink a light white three times, then restore it. The render loop leaves it alone meanwhile.
    public func identify(_ d: LightDevice) {
        guard !paused.contains(d.id) else { return }
        paused.insert(d.id)
        syncRender()
        for i in 0..<6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.35) {
                if i % 2 == 0 { d.setColor(.white); d.setBrightness(1) } else { d.setColor(.black) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self else { return }
            paused.remove(d.id)
            syncRender()
            if let current = devices.first(where: { $0.id == d.id }) { reapply(current) }
        }
    }

    private var effectivelyOn: Bool { masterPower && !(followDisplaySleep && displaysAsleep) }

    /// Push a light's state to the hardware. `previous` lets us skip unchanged parts (no flashing on slider drags).
    private func apply(to d: LightDevice, previous: LightState? = nil) {
        let s = state(of: d)
        if previous == nil { log.notice("full re-apply to \(d.id, privacy: .public)") }
        guard effectivelyOn, s.power else {
            d.setPower(false)
            return
        }
        let full = previous == nil || previous?.power == false || previous?.mode != s.mode
        if full { d.setPower(true) }
        if full || previous?.brightness != s.brightness { d.setBrightness(s.brightness) }
        switch s.mode {
        case .solid:
            if full || previous?.color != s.color { d.setColor(s.color) }
        case .effect:
            // A solid frame first stops any firmware effect still running on the light. Use the colour the
            // effect is showing right now so a re-apply (reconnect, wake) doesn't blink.
            if full {
                let current = previews.latest[d.id].map(RGB.average)
                    ?? s.effect.color(at: 0, index: 0, phase: 0, s.color, s.color2)
                d.setColor(current)
            }
        case .native:
            // A built-in effect picked for a room only runs on the lights that have it; the rest show the colour.
            guard let e = s.nativeEffect, d.nativeEffects.contains(where: { $0.id == e.id }) else {
                if full || previous?.color != s.color { d.setColor(s.color) }
                return
            }
            if full || previous?.nativeEffect != e || previous?.speed != s.speed || previous?.color != s.color {
                d.startNativeEffect(e, speed: s.speed, color: s.color)
            }
        }
    }

    // MARK: - Render loop

    private func syncRender() {
        let ds = devices.filter { $0.isReachable && !paused.contains($0.id) }.map {
            RenderDevice(device: $0, id: $0.id, ledCount: $0.ledCount, maxFPS: $0.maxFPS, perLED: $0.capabilities.contains(.perLED))
        }
        let st = states, active = effectivelyOn
        let animating = active && ds.contains { st[$0.id].map { $0.power && $0.mode == .effect } ?? false }
        renderQueue.async { [weak self] in
            guard let self else { return }
            rDevices = ds
            rStates = st
            rActive = active
            // Nothing to animate: publish the still previews once, after any tick already queued.
            if active && !animating {
                var still: [String: [RGB]] = [:]
                for d in ds { if let s = st[d.id], let p = Self.stillPreview(s) { still[d.id] = p } }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.previews.push(still) }
                }
            }
        }
        setRenderTimer(running: animating)
    }

    private func setRenderTimer(running: Bool) {
        guard let renderTimer, running != renderTimerRunning else { return }
        renderTimerRunning = running
        if running { renderTimer.resume() } else { renderTimer.suspend() }
    }

    /// Preview of a light that isn't streaming an effect.
    private nonisolated static func stillPreview(_ s: LightState) -> [RGB]? {
        guard s.power else { return nil }
        switch s.mode {
        case .solid: return [s.color]
        case .native: return [s.color, s.color2]
        case .effect: return nil
        }
    }

    private nonisolated func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = min(0.25, now - rLastTick)
        rLastTick = now
        guard rActive else { return }

        let bulbs = rDevices.filter { $0.ledCount <= 1 }
        var newPreview: [String: [RGB]] = [:]
        let wantPreview = now - rLastPreview > 0.1

        for d in rDevices {
            guard let s = rStates[d.id], s.power else { continue }
            switch s.mode {
            case .solid, .native:
                if wantPreview { newPreview[d.id] = Self.stillPreview(s) }
            case .effect:
                let phase = (rPhase[d.id] ?? 0) + dt * Effect.rate(forSpeed: s.speed)
                rPhase[d.id] = phase
                // Bulbs get a spot along the house so waves travel from light to light.
                let offset = d.ledCount <= 1 ? Double(bulbs.firstIndex { $0.id == d.id } ?? 0) / Double(max(1, bulbs.count)) : 0
                let span = d.ledCount <= 1 ? 0 : 1
                let frame = s.effect.frame(count: d.ledCount, offset: offset, span: Double(span), phase: phase, s.color, s.color2)
                if now - (rLastSent[d.id] ?? 0) >= 1 / d.maxFPS {
                    rLastSent[d.id] = now
                    if d.perLED { d.device.setFrame(frame) } else { d.device.setColor(RGB.average(frame)) }
                }
                if wantPreview { newPreview[d.id] = frame.count > 24 ? stride(from: 0, to: frame.count, by: frame.count / 24).map { frame[$0] } : frame }
            }
        }
        if wantPreview {
            rLastPreview = now
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.previews.push(newPreview) }
            }
        }
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var states: [String: LightState]
        var rooms: [Room]
        var target: Target
        var followDisplaySleep: Bool
        var masterPower: Bool
        var lastUsed: LightState
        var customNames: [String: String]?
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.storeURL),
              let s = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        isLoading = true
        defer { isLoading = false }
        states = s.states
        rooms = s.rooms
        target = s.target
        followDisplaySleep = s.followDisplaySleep
        masterPower = s.masterPower
        lastUsed = s.lastUsed
        customNames = s.customNames ?? [:]
    }

    private func save() {
        guard !isLoading else { return }
        saveWork?.cancel()
        let s = Stored(states: states, rooms: rooms, target: target, followDisplaySleep: followDisplaySleep,
                       masterPower: masterPower, lastUsed: lastUsed, customNames: customNames)
        let w = DispatchWorkItem {
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: Self.storeURL, options: .atomic) }
        }
        saveWork = w
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5, execute: w)
    }
}
