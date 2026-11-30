import Testing
@testable import GlowdeckCore

@MainActor
struct PreviewStoreTests {
    @Test func publishesOnlyWhenChangedAndVisible() {
        let store = PreviewStore()
        var publishes = 0
        let sub = store.objectWillChange.sink { publishes += 1 }
        defer { sub.cancel() }

        let a = ["bar": [RGB.white]], b = ["bar": [RGB.black]]
        store.push(a)
        store.push(a)  // same frame: no republish
        #expect(publishes == 1)

        store.isVisible = { false }
        store.push(b)  // hidden: no republish, but `latest` stays current
        #expect(publishes == 1)
        #expect(store.latest == b)
        #expect(store.colors == a)

        store.isVisible = { true }
        store.push(b)
        #expect(publishes == 2)
        #expect(store.colors == b)
    }
}
