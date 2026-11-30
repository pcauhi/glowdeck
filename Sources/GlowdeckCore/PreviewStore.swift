import Combine
import Foundation

/// Live colours per device for the on-screen previews (LED bars, chips, ambient glow).
///
/// Kept apart from `LightManager` on purpose: it changes up to 10×/s while an effect runs, and if it lived on
/// the manager every view observing the manager (the whole menu and dashboard, plus the menu bar icon) would
/// re-render that often, all day. Only the small preview views observe this store.
@MainActor
public final class PreviewStore: ObservableObject {
    /// What the previews show. Only republished when it changes and someone can see it.
    @Published public private(set) var colors: [String: [RGB]] = [:]

    /// The newest frame, always current (used by `LightManager` to re-apply without a blink).
    public private(set) var latest: [String: [RGB]] = [:]

    /// Decides whether a preview is on screen right now. Set by the app; defaults to "yes".
    public var isVisible: () -> Bool = { true }

    public init() {}

    func push(_ new: [String: [RGB]]) {
        latest = new
        guard new != colors, isVisible() else { return }
        colors = new
    }
}
