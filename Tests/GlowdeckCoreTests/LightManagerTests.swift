import Foundation
import Testing
@testable import GlowdeckCore

/// Serialized: they share `LightManager.storeName`, which points at a throwaway file (never the real state.json).
@MainActor
@Suite(.serialized)
struct LightManagerTests {
    init() {
        LightManager.storeName = "glowdeck-tests-state"
        try? FileManager.default.removeItem(at: LightManager.storeURL)
    }

    private func lamp(_ id: String = "test:lamp") -> LightDevice {
        LightDevice(id: id, brand: "Test", name: "Lamp", kind: .bulb, capabilities: [.color, .brightness])
    }

    /// Launching used to save a half-loaded state (no custom names, default lastUsed) over state.json.
    @Test func launchKeepsCustomNamesAndLastUsed() async throws {
        let d = lamp()
        let first = LightManager(providers: [])
        first.rename(d, to: "Desk")
        first.update(.all) { $0.color = RGB(10, 20, 30) }
        try await Task.sleep(for: .milliseconds(800))

        _ = LightManager(providers: [])  // a launch
        try await Task.sleep(for: .milliseconds(800))

        let next = LightManager(providers: [])
        #expect(next.displayName(d) == "Desk")
        #expect(next.lastUsed.color == RGB(10, 20, 30))
    }

    @Test func deletingTargetedRoomResetsTarget() {
        let m = LightManager(providers: [])
        let room = Room(name: "Office")
        m.rooms = [room]
        m.target = .room(room.id)
        m.deleteRoom(room.id)
        #expect(m.rooms.isEmpty)
        #expect(m.target == .all)
    }

    @Test func forgetRemovesEverything() {
        let d = lamp()
        let m = LightManager(providers: [])
        var room = Room(name: "Office")
        room.deviceIDs = [d.id]
        m.rooms = [room]
        m.rename(d, to: "Desk")
        m.target = .device(d.id)
        m.forget(d)
        #expect(m.displayName(d) == "Lamp")
        #expect(m.rooms[0].deviceIDs.isEmpty)
        #expect(m.target == .all)
        #expect(m.states[d.id] == nil)
    }

    /// With nothing animating the render timer is suspended, so still previews must be pushed on change.
    @Test func previewsFollowStateWithAndWithoutRenderLoop() async throws {
        let d = lamp()
        let m = LightManager(providers: [OneLightProvider(d)])
        m.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.devices.count == 1)

        m.update(.all) { $0.power = true; $0.mode = .solid; $0.color = RGB(255, 0, 0) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.previews.latest[d.id] == [RGB(255, 0, 0)])

        m.update(.all) { $0.mode = .effect; $0.effect = .rainbow; $0.speed = 1 }
        try await Task.sleep(for: .milliseconds(300))
        let a = m.previews.latest[d.id]
        try await Task.sleep(for: .milliseconds(300))
        #expect(a != nil && m.previews.latest[d.id] != a)  // the render loop is running

        m.update(.all) { $0.mode = .solid; $0.color = RGB(0, 0, 255) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(m.previews.latest[d.id] == [RGB(0, 0, 255)])
    }
}

private final class OneLightProvider: DeviceProvider {
    let family = "Test"
    let light: LightDevice
    init(_ light: LightDevice) { self.light = light }
    func start(_ context: ProviderContext) { context.found(light) }
    func scan() {}
}
