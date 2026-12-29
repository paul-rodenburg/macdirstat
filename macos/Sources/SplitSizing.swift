import Foundation

// The handle always owns space, even with no graph. Only the bottom graph can collapse.
struct SplitSizing {
    let vertical: Bool
    let length: CGFloat
    var handle: CGFloat { min(max(0, length), vertical ? 12 : 9) }
    var available: CGFloat { max(0, length - handle) }
    private var minimum: CGFloat { min(vertical ? 130 : 220, available / 2) }

    func first(_ fraction: Double) -> CGFloat {
        min(max(available * fraction, minimum), vertical ? available : available - minimum)
    }

    func fraction(at offset: CGFloat) -> Double {
        guard available > 0 else { return 0.5 }
        if vertical && offset >= available - min(12, available / 4) { return 1 }
        return first(offset / available) / available
    }
}
