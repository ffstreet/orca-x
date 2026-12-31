/// Where an observed window is, which decides the background input it can take.
public enum WindowVisibility: Equatable {
    case onScreen
    case minimized
    case appHidden
    case otherSpace
    /// In another Stage Manager stage; `inStrip` when CoreGraphics still reports its thumbnail on screen.
    case offStage(inStrip: Bool)

    public var reason: String {
        switch self {
        case .onScreen: return "is on screen"
        case .minimized: return "is minimized"
        case .appHidden: return "belongs to a hidden app"
        case .otherSpace: return "is on another Space"
        case .offStage: return "is in another Stage Manager stage"
        }
    }

    public var isOffStage: Bool {
        if case .offStage = self { return true }
        return false
    }

    /// Points on an off-stage window would land on its strip thumbnail.
    public var takesBackgroundPointer: Bool {
        self == .onScreen
    }

    /// Keys go to the window, not a point, so a window whose thumbnail is on screen takes them like an on-screen one.
    public var takesBackgroundKeys: Bool {
        switch self {
        case .onScreen, .offStage(inStrip: true): return true
        case .minimized, .appHidden, .otherSpace, .offStage(inStrip: false): return false
        }
    }
}
