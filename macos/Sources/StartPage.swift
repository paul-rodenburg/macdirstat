import AppKit
import SwiftUI

// The first page of a tool that has something to choose: what it does, its options and a large button.
struct StartPage<Options: View>: View {
    let icon: String
    let title: String
    let text: String
    var points: [String] = []
    var button: String?
    var buttonIcon = "sparkle.magnifyingglass"
    var enabled = true
    var start: () -> Void = {}
    @ViewBuilder let options: Options

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Image(systemName: icon).font(.system(size: 52, weight: .medium)).foregroundStyle(.white).frame(width: 120, height: 120)
                    .glassEffect(.regular.tint(.accentColor), in: .rect(cornerRadius: 34)).accessibilityHidden(true)
                VStack(spacing: 8) {
                    Text(title).font(.largeTitle.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
                    Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                    if !points.isEmpty { Text(points.joined(separator: "  •  ")).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.top, 4) }
                }
                options.frame(maxWidth: 340)
                if let button {
                    Button(action: start) {
                        Label(button, systemImage: buttonIcon).font(.title3.weight(.semibold)).padding(.horizontal, 22).padding(.vertical, 5)
                    }.buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.extraLarge).keyboardShortcut(.defaultAction).disabled(!enabled)
                }
            }.padding(24).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment).scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension StartPage where Options == EmptyView {
    init(icon: String, title: String, text: String, points: [String] = [], button: String? = nil, buttonIcon: String = "sparkle.magnifyingglass", enabled: Bool = true, start: @escaping () -> Void = {}) {
        self.init(icon: icon, title: title, text: text, points: points, button: button, buttonIcon: buttonIcon, enabled: enabled, start: start) { EmptyView() }
    }
}

// Tools without options begin when they are opened. The page only appears when the person stopped that.
struct AutoStart<Page: View>: View {
    let ready: Bool
    let start: () -> Void
    @ViewBuilder let page: Page
    @State private var started = false

    var body: some View {
        Group { if started, ready { page } else { Color.clear } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: ready) {
                guard ready, !started else { return }
                start()
                started = true
            }
    }
}

extension View {
    // Lets the GPU draw rolling digits. Blurring them takes a processor core otherwise, which makes a slider stutter.
    // The digits move outside the line, so they get some room.
    func rolling(_ value: some Equatable, room: CGFloat = 12) -> some View {
        padding(room).drawingGroup().padding(-room).animation(.snappy, value: value)
    }
}

extension [String] {
    // The text that needs the most room in a button.
    var widest: String {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        return map { ($0, ($0 as NSString).size(withAttributes: [.font: font]).width) }.max { $0.1 < $1.1 }?.0 ?? ""
    }
}

// A slider that stops at a few values.
struct StepSlider: View {
    let title: String
    let steps: [Int]
    let name: (Int) -> String
    @Binding var value: Int

    private var index: Int { steps.indices.min { abs(steps[$0] - value) < abs(steps[$1] - value) }! }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(name(steps[index])).fontWeight(.semibold).monospacedDigit().contentTransition(.numericText(value: Double(index))).animation(.snappy, value: index)
            }.accessibilityHidden(true)
            Slider(value: Binding(get: { Double(index) }, set: { let new = steps[min(max(Int($0.rounded()), 0), steps.count - 1)]; if new != value { value = new } }), in: 0...Double(steps.count - 1), step: 1) { Text(title) }
                .labelsHidden().controlSize(.large).accessibilityValue(name(steps[index]))
        }
    }
}

enum Steps {
    static let months = [1, 3, 6, 12, 24]
    // In MB for unused files and in kB for duplicates.
    static let unused = [10, 50, 100, 500, 1000], duplicates = [0, 100, 1000, 10_000, 100_000]
    static func month(_ count: Int) -> String {
        switch count {
        case 1: String(localized: "1 month")
        case 3: String(localized: "3 months")
        case 6: String(localized: "6 months")
        case 12: String(localized: "1 year")
        default: String(localized: "2 years")
        }
    }
    static func megabytes(_ count: Int) -> String { Format.size(Int64(count) * 1_000_000) }
    static func kilobytes(_ count: Int) -> String { count == 0 ? String(localized: "1 byte") : Format.size(Int64(count) * 1000) }
}

// Keeps the sliders of a list out of the way: the button shows their values and opens them.
struct OptionsButton<Content: View>: View {
    let summary: String
    // The button keeps the width of its longest text. Otherwise its popover would move under the pointer while a slider is dragged.
    let all: [String]
    @ViewBuilder let content: Content
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            Label { ZStack { Text(all.widest).hidden(); Text(summary) }.lineLimit(1).monospacedDigit() } icon: { Image(systemName: "slider.horizontal.3") }
        }
            .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large).fixedSize()
            .accessibilityLabel("Options").accessibilityValue(summary)
            .popover(isPresented: $open, arrowEdge: .bottom) { VStack(spacing: 18) { content }.padding(20).frame(width: 330).modifier(LanguageEnvironment()) }
    }
}

struct GlassSearchField: View {
    @Binding var text: String
    var prompt: LocalizedStringKey = "Search"
    var height: CGFloat = 28
    var submit: () -> Void = {}

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $text).textFieldStyle(.plain).onSubmit(submit)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Clear")
            }
        }.padding(.horizontal, 10).frame(height: height).glassEffect(.regular.interactive(), in: .capsule)
    }
}

// A segmented control whose selection is blue glass, which the one of the system can't be. The selection can be dragged too.
struct GlassSwitch<Value: Hashable>: View {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let items: [(value: Value, name: LocalizedStringKey)]
    var padding: CGFloat = 24
    @State private var frames = [Value: CGRect]()
    @State private var dragging = false
    @Namespace private var space
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.value) { item in
                let chosen = item.value == selection
                Text(item.name).fontWeight(.medium).foregroundStyle(chosen ? .white : .primary).lineLimit(1).padding(.horizontal, padding).frame(height: 32)
                    .background {
                        if chosen {
                            Color.clear.glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
                                .scaleEffect(dragging ? 1.12 : 1).matchedGeometryEffect(id: "selection", in: space)
                        }
                    }
                    .contentShape(.capsule)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("switch")) } action: { frames[item.value] = $0 }
                    .onTapGesture { selection = item.value }
            }
        }
        .padding(2).background(.quaternary.opacity(0.6), in: .capsule).coordinateSpace(.named("switch"))
        .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("switch")).onChanged { drag in
            dragging = true
            if let value = items.first(where: { frames[$0.value].map { $0.minX...$0.maxX ~= drag.location.x } == true })?.value, value != selection { selection = value }
        }.onEnded { _ in dragging = false })
        .animation(.snappy, value: selection).animation(.snappy, value: dragging).opacity(enabled ? 1 : 0.5).fixedSize()
        .accessibilityRepresentation { Picker(title, selection: $selection) { ForEach(items, id: \.value) { Text($0.name).tag($0.value) } } }
    }
}
