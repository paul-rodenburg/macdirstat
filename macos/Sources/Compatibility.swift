import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The app runs on macOS 14 and later. Newer parts of the design and the system go through this file, with a fallback for older versions.

extension View {
    // Liquid Glass, or a plain material before macOS 26.
    @ViewBuilder func glass<S: Shape>(tint: Color? = nil, interactive: Bool = false, in shape: S) -> some View {
        if #available(macOS 26, *) {
            glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        } else if let tint {
            background(tint, in: shape)
        } else {
            background(.regularMaterial, in: shape).overlay { shape.stroke(.separator, lineWidth: 0.5).allowsHitTesting(false) }
        }
    }

    @ViewBuilder func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    // Buttons below something that scrolls.
    @ViewBuilder func bottomBar<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if #available(macOS 26, *) { safeAreaBar(edge: .bottom, content: content) } else {
            safeAreaInset(edge: .bottom, spacing: 0) { content().background(.bar) }
        }
    }

    @ViewBuilder func hidesTitle(_ hidden: Bool) -> some View {
        if #available(macOS 15, *) { toolbar(removing: hidden ? .title : nil) } else { self }
    }

    @ViewBuilder func onOptionKey(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(macOS 15, *) { onModifierKeysChanged(mask: .option) { action($1.contains(.option)) } } else { modifier(OptionKey(action: action)) }
    }

    @ViewBuilder func dividerPointer(vertical: Bool) -> some View {
        if #available(macOS 15, *) { pointerStyle(vertical ? .rowResize : .columnResize) } else { modifier(HoverCursor(cursor: vertical ? .resizeUpDown : .resizeLeftRight)) }
    }

    @ViewBuilder func resizePointer(_ edge: PointerEdge) -> some View {
        if #available(macOS 15, *) {
            let position: FrameResizePosition = switch edge { case .leading: .leading; case .trailing: .trailing; case .bottom: .bottom; case .bottomLeading: .bottomLeading; case .bottomTrailing: .bottomTrailing }
            pointerStyle(.frameResize(position: position))
        } else {
            // Before macOS 15 there is no diagonal pointer for apps.
            modifier(HoverCursor(cursor: edge == .leading || edge == .trailing ? .resizeLeftRight : edge == .bottom ? .resizeUpDown : .crosshair))
        }
    }
}

enum PointerEdge { case leading, trailing, bottom, bottomLeading, bottomTrailing }

private struct HoverCursor: ViewModifier {
    let cursor: NSCursor
    @State private var inside = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                guard hovering != inside else { return }
                inside = hovering
                if hovering { cursor.push() } else { NSCursor.pop() }
            }
            .onDisappear { if inside { NSCursor.pop(); inside = false } }
    }
}

private struct OptionKey: ViewModifier {
    let action: (Bool) -> Void
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear {
                action(NSEvent.modifierFlags.contains(.option))
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { action($0.modifierFlags.contains(.option)); return $0 }
            }
            .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}

// Content in the middle that only scrolls when it doesn't fit.
struct CenteredScroll<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 15, *) {
            ScrollView { content }.defaultScrollAnchor(.center, for: .alignment).scrollBounceBehavior(.basedOnSize)
        } else {
            GeometryReader { geometry in
                ScrollView { content.frame(minHeight: geometry.size.height) }.scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

// Separates groups of buttons. Before macOS 26 they have no shared background to separate.
struct ToolbarGap: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26, *) { ToolbarSpacer(.fixed) }
    }
}

extension Scene {
    // Windows don't come back by themselves. Before macOS 15 the app delegate takes care of that.
    func opensFresh(suppressed: Bool) -> some Scene {
        if #available(macOS 15, *) { return restorationBehavior(.disabled).defaultLaunchBehavior(suppressed ? .suppressed : .automatic) }
        return self
    }
}

extension Color {
    var lighter: Color {
        if #available(macOS 15, *) { return mix(with: .white, by: 0.1) }
        return Color(nsColor: NSColor(self).blended(withFraction: 0.1, of: .white) ?? NSColor(self))
    }
}

// Icons that older versions don't have would stay empty.
enum Symbol {
    static var step: String { if #available(macOS 14.1, *) { "chevron.compact.forward" } else { "chevron.forward" } }
    static var finder: String { if #available(macOS 26, *) { "finder" } else { "folder" } }
}

extension NSSavePanel {
    // Lets people choose one of the allowed file formats.
    @MainActor func offerFormats() {
        if #available(macOS 15, *) { showsContentTypes = true } else { accessoryView = FormatPicker(panel: self) }
    }
}

final class FormatPicker: NSStackView {
    private weak var panel: NSSavePanel?
    private let types: [UTType]
    let menuButton = NSPopUpButton()

    init(panel: NSSavePanel) {
        self.panel = panel
        types = panel.allowedContentTypes
        super.init(frame: .zero)
        for type in types { menuButton.addItem(withTitle: type.localizedDescription ?? type.preferredFilenameExtension ?? type.identifier) }
        menuButton.target = self
        menuButton.action = #selector(choose)
        addArrangedSubview(NSTextField(labelWithString: String(localized: "File Format:")))
        addArrangedSubview(menuButton)
        edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 12, right: 20)
        choose()
    }

    required init?(coder: NSCoder) { nil }

    // The panel gives the name the extension of the first type.
    @objc func choose() {
        guard types.indices.contains(menuButton.indexOfSelectedItem) else { return }
        panel?.allowedContentTypes = [types[menuButton.indexOfSelectedItem]]
    }
}
