import Foundation

// Treemap layouts ported from WinDirStat (windirstat/Controls/TreeMapLayout.cpp and HilbertMooreTreeMap.cpp).

struct PixelRect: Equatable {
    var left: Int, top: Int, right: Int, bottom: Int
    var width: Int { right - left }
    var height: Int { bottom - top }
    var isEmpty: Bool { width <= 0 || height <= 0 }
    func contains(_ x: Int, _ y: Int) -> Bool { x >= left && x < right && y >= top && y < bottom }
    var cgRect: CGRect { CGRect(x: left, y: top, width: width, height: height) }
}

enum TreemapStyle: String, CaseIterable, Identifiable {
    case rows = "Rows", squarified = "Squarified", hilbert = "Hilbert Curve", moore = "Moore Curve"
    var id: Self { self }
}

// The direction in which a space-filling curve crosses a tile.
struct Orientation: Equatable {
    var rotation = 0
    var clockwise = true
}

enum TreemapLayout {
    typealias Region = (rect: PixelRect, state: Orientation)

    // Weights are sorted from large to small.
    static func arrange(_ weights: [Int64], in bounds: PixelRect, style: TreemapStyle, state: Orientation = Orientation()) -> [Region] {
        let empty = PixelRect(left: bounds.left, top: bounds.top, right: bounds.left, bottom: bounds.top)
        var regions = [Region](repeating: (empty, state), count: weights.count)
        let total = weights.total { $0 }
        guard !weights.isEmpty, !bounds.isEmpty, total > 0 else { return regions }
        switch style {
        case .rows: rows(weights, weights.reduce(0) { $0 + Double($1) }, bounds, state, &regions)
        case .squarified: squarified(weights, total, bounds, state, &regions)
        case .hilbert: Curve.arrange(weights, bounds, state, moore: false, &regions)
        case .moore: Curve.arrange(weights, bounds, state, moore: true, &regions)
        }
        return regions
    }

    private static func rows(_ weights: [Int64], _ total: Double, _ bounds: PixelRect, _ state: Orientation, _ regions: inout [Region]) {
        let horizontal = bounds.width >= bounds.height
        let ratio = horizontal ? Double(bounds.width) / Double(bounds.height) : Double(bounds.height) / Double(bounds.width)
        let extent = Double(horizontal ? bounds.height : bounds.width), columns = Double(horizontal ? bounds.width : bounds.height)
        var top = Double(horizontal ? bounds.top : bounds.left)
        var begin = 0
        while begin < weights.count {
            var weight = 0.0, fraction = 0.0
            var end = begin
            while end < weights.count, weights[end] > 0 {
                let child = Double(weights[end])
                let candidate = (weight + child) / total
                if child / total * ratio / candidate / candidate < 0.4 { break }
                weight += child
                fraction = candidate
                end += 1
            }
            if end == begin { return }
            let last = end == weights.count || weights[end] == 0
            let nextTop = top + fraction * extent
            let bottom = last ? (horizontal ? bounds.bottom : bounds.right) : Int(nextTop)
            var left = Double(horizontal ? bounds.left : bounds.top)
            for index in begin..<end {
                let next = left + Double(weights[index]) / weight * columns
                let right = index + 1 == end ? (horizontal ? bounds.right : bounds.bottom) : Int(next)
                regions[index].rect = horizontal ? PixelRect(left: Int(left), top: Int(top), right: right, bottom: bottom)
                    : PixelRect(left: Int(top), top: Int(left), right: bottom, bottom: right)
                left = next
            }
            if last { return }
            top = nextTop
            begin = end
        }
    }

    private static func squarified(_ weights: [Int64], _ total: Int64, _ bounds: PixelRect, _ state: Orientation, _ regions: inout [Region]) {
        var remaining = bounds, left = total, head = 0
        let density = Double(total) / Double(bounds.width) / Double(bounds.height)
        while head < weights.count, !remaining.isEmpty {
            let horizontal = remaining.width >= remaining.height
            let thickness = Double(horizontal ? remaining.height : remaining.width)
            let square = thickness * thickness * density
            var worst = Double.infinity, row: Int64 = 0, end = head
            while end < weights.count, weights[end] > 0 {
                let next = Double(row) + Double(weights[end])
                let shape = max(square * Double(weights[head]) / (next * next), next * next / square / Double(weights[end]))
                if shape > worst { break }
                row = row.adding(weights[end])
                end += 1
                worst = shape
            }
            if row == 0 { return }
            let extent = horizontal ? remaining.width : remaining.height
            let width = row < left ? min(max(Int(Double(row) / Double(left) * Double(extent)), 1), extent) : extent
            var box = remaining
            if horizontal { box.right = box.left + width } else { box.bottom = box.top + width }
            var begin = Double(horizontal ? box.top : box.left)
            for index in head..<end {
                let next = begin + Double(weights[index]) / Double(row) * Double(horizontal ? box.height : box.width)
                let stop = index + 1 == end ? (horizontal ? box.bottom : box.right) : Int(next)
                regions[index].rect = horizontal ? PixelRect(left: box.left, top: Int(begin), right: box.right, bottom: stop)
                    : PixelRect(left: Int(begin), top: box.top, right: stop, bottom: box.bottom)
                begin = next
            }
            if horizontal { remaining.left += width } else { remaining.top += width }
            left -= row
            head = end
        }
    }
}

private enum Curve {
    struct Area {
        var left = 0.0, bottom = 0.0, right = 0.0, top = 0.0
        var state = Orientation()

        var aspect: Double {
            let short = min(right - left, top - bottom)
            return short > 0 ? max(right - left, top - bottom) / short : .infinity
        }

        func turned(_ quarters: Int, reversed: Bool = false) -> Area {
            var copy = self
            copy.state.rotation = (state.rotation + quarters) % 4
            if reversed { copy.state.clockwise.toggle() }
            return copy
        }

        // Splits along the curve. A vertical split uses the next axis.
        func across(_ fraction: Double) -> (Area, Area) { split(fraction, state.rotation) }
        func along(_ fraction: Double) -> (Area, Area) { split(fraction, (state.rotation + 1) % 4) }

        private func split(_ fraction: Double, _ axis: Int) -> (Area, Area) {
            let reverse = axis == 2 || axis == 3
            let position = min(max(reverse ? 1 - fraction : fraction, 0), 1)
            var low = self, high = self
            if axis % 2 == 0 {
                low.right = left + (right - left) * position
                high.left = low.right
            } else {
                low.top = bottom + (top - bottom) * position
                high.bottom = low.top
            }
            return reverse ? (high, low) : (low, high)
        }
    }

    private static func share(_ part: Double, _ whole: Double) -> Double { whole > 0 ? part / whole : 0 }

    private static func candidates(_ w: [Double], _ area: Area, moore: Bool) -> [[Area]] {
        let all = w.reduce(0, +)
        switch w.count {
        case 1: return [[area]]
        case 2:
            let (a, b) = area.across(share(w[0], all))
            return [moore ? [a.turned(1), b.turned(3)] : [a, b]]
        case 3:
            if moore {
                let (a, rest) = area.across(share(w[0], all))
                let (c, b) = rest.along(share(w[2], w[1] + w[2]))
                let (most, z) = area.across(share(w[0] + w[1], all))
                let (x, y) = most.along(share(w[0], w[0] + w[1]))
                return [[a.turned(1), b.turned(3), c.turned(3)], [x.turned(1), y.turned(1), z.turned(3)]]
            }
            let (a, rest) = area.across(share(w[0], all))
            let (b, c) = rest.across(share(w[1], w[1] + w[2]))
            let (outer, middle) = area.along(share(w[0] + w[2], all))
            let (x, z) = outer.across(share(w[0], w[0] + w[2]))
            return [[a, b, c], [x.turned(3, reversed: true), middle, z.turned(1, reversed: true)]]
        default:
            let (first, second) = area.across(share(w[0] + w[1], all))
            if moore {
                let (a, rest) = area.across(share(w[0], all))
                let (opposite, b) = rest.along(share(w[2] + w[3], w[1] + w[2] + w[3]))
                let (d, c) = opposite.along(share(w[3], w[2] + w[3]))
                let (most, z) = area.across(share(w[0] + w[1] + w[2], all))
                let (pair, y) = most.along(share(w[0] + w[1], w[0] + w[1] + w[2]))
                let (v, x) = pair.along(share(w[0], w[0] + w[1]))
                let (p, q) = first.along(share(w[0], w[0] + w[1]))
                let (s, r) = second.along(share(w[3], w[2] + w[3]))
                return [[a.turned(1), b.turned(3), c.turned(3), d.turned(3)], [v.turned(1), x.turned(1), y.turned(1), z.turned(3)],
                        [p.turned(1), q.turned(1), r.turned(3), s.turned(3)]]
            }
            let (a, b) = first.across(share(w[0], w[0] + w[1]))
            let (c, d) = second.across(share(w[2], w[2] + w[3]))
            let (restLeft, middleLeft) = area.along(share(w[0] + w[2] + w[3], all))
            let (e, oppositeLeft) = restLeft.across(share(w[0], w[0] + w[2] + w[3]))
            let (h, g) = oppositeLeft.along(share(w[3], w[2] + w[3]))
            let (restRight, middleRight) = area.along(share(w[0] + w[1] + w[3], all))
            let (oppositeRight, l) = restRight.across(share(w[0] + w[1], w[0] + w[1] + w[3]))
            let (i, j) = oppositeRight.along(share(w[0], w[0] + w[1]))
            let (outside, inside) = area.along(share(w[0] + w[3], all))
            let (m, p) = outside.across(share(w[0], w[0] + w[3]))
            let (n, o) = inside.across(share(w[1], w[1] + w[2]))
            return [[a, b, c, d],
                    [e.turned(3, reversed: true), middleLeft, g.turned(1, reversed: true), h.turned(1, reversed: true)],
                    [i.turned(3, reversed: true), j.turned(3, reversed: true), middleRight, l.turned(1, reversed: true)],
                    [m.turned(3, reversed: true), n, o, p.turned(1, reversed: true)]]
        }
    }

    // Splits a range into four parts of similar weight.
    private static func partition(_ range: Range<Int>, _ prefix: [Double]) -> [Range<Int>] {
        func weight(_ part: Range<Int>) -> Double { prefix[part.upperBound] - prefix[part.lowerBound] }
        func imbalance(_ begin: Int, _ middle: Int, _ end: Int) -> Double { abs(prefix[middle] - (prefix[end] + prefix[begin]) / 2) }
        let mean = weight(range) / 4
        var left = range.lowerBound + 1, right = range.lowerBound + 3
        var best = [Range<Int>](), lowest = Double.infinity
        for middle in (range.lowerBound + 2)..<(range.upperBound - 1) {
            left = min(left, middle - 1)
            right = max(right, middle + 1)
            while left + 1 < middle, imbalance(range.lowerBound, left + 1, middle) < imbalance(range.lowerBound, left, middle) { left += 1 }
            while right + 1 < range.upperBound, imbalance(middle, right + 1, range.upperBound) < imbalance(middle, right, range.upperBound) { right += 1 }
            let variance = [range.lowerBound..<left, left..<middle, middle..<right, right..<range.upperBound]
                .reduce(0) { $0 + (weight($1) - mean) * (weight($1) - mean) }
            if variance < lowest {
                lowest = variance
                best = [range.lowerBound..<left, left..<middle, middle..<right, right..<range.upperBound]
            }
        }
        return best
    }

    private static func layout(_ area: Area, _ prefix: [Double], _ range: Range<Int>, moore: Bool, _ output: inout [Area]) {
        let parts = range.count > 4 ? partition(range, prefix) : range.map { $0..<$0 + 1 }
        var weights = parts.map { prefix[$0.upperBound] - prefix[$0.lowerBound] }
        if !area.state.clockwise { weights.reverse() }
        var best = [Area](), difference = Double.infinity
        for option in candidates(weights, area, moore: moore) {
            let value = abs(option.reduce(0) { $0 + $1.aspect } / Double(option.count) - 1)
            if best.isEmpty || value < difference { best = option; difference = value }
        }
        if !area.state.clockwise { best.reverse() }
        for (part, box) in zip(parts, best) {
            if range.count <= 4 { output[part.lowerBound] = box }
            else if part.count == 1 { output[part.lowerBound] = box }
            else { layout(box, prefix, part, moore: false, &output) }
        }
    }

    static func arrange(_ weights: [Int64], _ bounds: PixelRect, _ state: Orientation, moore: Bool, _ regions: inout [TreemapLayout.Region]) {
        let count = weights.firstIndex(of: 0) ?? weights.count
        var prefix = [0.0]
        prefix.reserveCapacity(count + 1)
        for weight in weights.prefix(count) { prefix.append(prefix.last! + Double(weight)) }
        var output = [Area](repeating: Area(), count: count)
        layout(Area(right: Double(bounds.width), top: Double(bounds.height), state: state), prefix, 0..<count, moore: moore, &output)
        func pixel(_ value: Double, _ limit: Int) -> Int { min(max(Int(value.rounded()), 0), limit) }
        for index in 0..<count {
            let area = output[index]
            regions[index] = (PixelRect(left: bounds.left + pixel(area.left, bounds.width), top: bounds.bottom - pixel(area.top, bounds.height),
                                        right: bounds.left + pixel(area.right, bounds.width), bottom: bounds.bottom - pixel(area.bottom, bounds.height)), area.state)
        }
    }
}
