import AppKit
import SwiftUI

/// The bubble hanging off a menu bar item.
///
/// Not an `NSPopover`: a popover insists on centring itself under its item and
/// re-aims itself whenever that item moves or changes width, which is exactly
/// what a countdown does every second. The panel would twitch under the cursor
/// mid-sentence. This one is placed once, when it opens, and never again — the
/// item can shuffle along the bar underneath it and the words stay put.
///
/// It also lets the pointer sit near a corner rather than dead centre, which a
/// popover only ever does by accident at the edge of a screen.
/// The bubble's shape, in numbers. Kept out of the window class so the shape
/// that draws it can read them without hopping to the main actor.
enum PanelMetrics {
    /// How far the pointer's tip sits from the bubble's trailing edge.
    static let pointerInset: CGFloat = 26
    static let pointerWidth: CGFloat = 15
    static let pointerHeight: CGFloat = 7
    static let radius: CGFloat = 10
}

@MainActor
final class PanelWindow {

    private var window: KeyPanel?
    private var hosting: NSHostingView<AnyView>?
    /// Where the pointer points, in the bubble's own coordinates. Fixed for as
    /// long as the bubble is open.
    private var pointerX: CGFloat = 0
    private var onClose: (() -> Void)?
    /// Clicks anywhere else — another app, the desktop, a menu bar extra like
    /// the clock — close the panel. Losing key status alone does not catch the
    /// menu bar cases: those never take key from a non-activating panel.
    private var clickMonitors: [Any] = []
    /// The window of the menu bar item the panel hangs from.
    private weak var itemWindow: NSWindow?

    var isShown: Bool { window?.isVisible ?? false }
    var appearance: NSAppearance? {
        get { window?.appearance }
        set { window?.appearance = newValue }
    }

    /// Opens `content` under `button`, or moves an already open bubble to it.
    func show<Content: View>(
        under button: NSStatusBarButton,
        appearance: NSAppearance?,
        content: Content,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose
        close(notify: false)

        let panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: Design.popoverWidth, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.appearance = appearance
        itemWindow = button.window
        panel.onResignKey = { [weak self] in self?.dismiss() }

        // Placed against the item as it stands right now, and left there.
        let anchor = anchorPoint(for: button)
        let frame = frame(for: NSSize(width: Design.popoverWidth, height: 1), anchoredAt: anchor)
        pointerX = min(
            max(anchor.x - frame.minX, PanelMetrics.radius + PanelMetrics.pointerWidth),
            Design.popoverWidth - PanelMetrics.radius - PanelMetrics.pointerWidth / 2
        )

        let root = AnyView(
            PanelChrome(pointerX: pointerX) { content }
                .frame(width: Design.popoverWidth)
        )
        let view = NSHostingView(rootView: root)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        panel.contentView = view
        hosting = view
        window = panel

        resize(to: view.fittingSize, keepingTopAt: frame.maxY, x: frame.minX)
        panel.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKey()
        watchForClicksOutside(panel)
    }

    /// A click on the item the panel hangs from is left to the item: it toggles
    /// the panel itself, and closing here first would make it reopen instead.
    private func watchForClicksOutside(_ panel: NSPanel) {
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: buttons, handler: { [weak self] _ in
            self?.dismiss()
        }) {
            clickMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: buttons, handler: { [weak self, weak panel] event in
            if let self, let panel, event.window !== panel, event.window !== self.itemWindow { self.close(notify: true) }
            return event
        }) {
            clickMonitors.append(local)
        }
    }

    /// Closes because of something outside the panel. macOS takes key away a
    /// few hundredths of a second before a click on the item reaches the item's
    /// action, so with the pointer there the action goes first: closing now
    /// would have it find nothing open, and open the panel again. If no action
    /// comes — Cmd-Tab with the pointer resting there — it closes after all.
    private func dismiss() {
        guard pointerIsOnItem else { return close(notify: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak window] in
            guard let self, let window, window === self.window, !window.isKeyWindow else { return }
            self.close(notify: true)
        }
    }

    /// Open-ended upwards: the topmost row of pixels still clicks the item.
    private var pointerIsOnItem: Bool {
        guard let frame = itemWindow?.frame else { return false }
        let pointer = NSEvent.mouseLocation
        return (frame.minX..<frame.maxX).contains(pointer.x) && pointer.y >= frame.minY
            && pointer.y <= frame.maxY + 1
    }

    /// The panel grows and shrinks as its slot changes state. Only its height
    /// ever gives: the top edge and the left edge are where they were put.
    func fit() {
        guard let window, let hosting else { return }
        let size = hosting.fittingSize
        guard abs(size.height - window.frame.height) > 0.5 else { return }
        resize(to: size, keepingTopAt: window.frame.maxY, x: window.frame.minX)
    }

    func close(notify: Bool = true) {
        clickMonitors.forEach { NSEvent.removeMonitor($0) }
        clickMonitors.removeAll()
        window?.onResignKey = nil
        window?.orderOut(nil)
        window = nil
        hosting = nil
        if notify { onClose?() }
    }

    // MARK: - Geometry

    private func resize(to size: NSSize, keepingTopAt top: CGFloat, x: CGFloat) {
        guard let window else { return }
        window.setFrame(
            NSRect(x: x, y: top - size.height, width: size.width, height: size.height),
            display: true
        )
        window.invalidateShadow()
    }

    /// The point on the underside of the menu bar the pointer aims at.
    private func anchorPoint(for button: NSStatusBarButton) -> CGPoint {
        if let rect = button.window?.frame, rect.width > 0, rect.height > 0,
           let screen = NSScreen.screens.first(where: { $0.frame.intersects(rect) }),
           rect.maxY >= screen.frame.maxY - 1 {
            return CGPoint(x: rect.midX, y: rect.minY)
        }
        // The item is hidden — a crowded menu bar collapses the ones that do not
        // fit, and its window is then off screen. The panel still has to appear,
        // so it hangs from under the right end of the bar instead.
        let screen = NSScreen.main ?? NSScreen.screens[0]
        return CGPoint(x: screen.frame.maxX - 40, y: screen.visibleFrame.maxY)
    }

    /// Hangs the bubble from `anchor` with the pointer near its trailing corner,
    /// nudged back onto the screen if that would push it off.
    private func frame(for size: NSSize, anchoredAt anchor: CGPoint) -> NSRect {
        var x = anchor.x - (size.width - PanelMetrics.pointerInset)
        let top = anchor.y - 2
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: anchor.x, y: anchor.y - 1)) })
            ?? NSScreen.main {
            let margin: CGFloat = 8
            x = min(x, screen.frame.maxX - size.width - margin)
            x = max(x, screen.frame.minX + margin)
        }
        return NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
    }
}

/// Borderless windows refuse key by default, and the duration field is the whole
/// point of the panel.
private final class KeyPanel: NSPanel {
    var onResignKey: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        // Clicking away dismisses it, the way a menu behaves.
        DispatchQueue.main.async { [weak self] in self?.onResignKey?() }
    }

    /// Escape closes the panel; borderless windows have no other way to.
    override func cancelOperation(_ sender: Any?) {
        NotificationCenter.default.post(name: .osumClosePanel, object: nil)
    }
}

/// The bubble itself: the panel's content, with a pointer poking out of the top
/// near one corner.
private struct PanelChrome<Content: View>: View {
    let pointerX: CGFloat
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(.top, PanelMetrics.pointerHeight)
            .background(
                BubbleShape(pointerX: pointerX)
                    .fill(Design.surface)
            )
            .overlay(
                BubbleShape(pointerX: pointerX)
                    .stroke(Design.hairline, lineWidth: 1)
            )
            .clipShape(BubbleShape(pointerX: pointerX))
    }
}

private struct BubbleShape: Shape {
    let pointerX: CGFloat

    func path(in rect: CGRect) -> Path {
        let radius = PanelMetrics.radius
        let height = PanelMetrics.pointerHeight
        let half = PanelMetrics.pointerWidth / 2
        let body = CGRect(
            x: rect.minX, y: rect.minY + height,
            width: rect.width, height: rect.height - height
        )

        var path = Path(roundedRect: body, cornerRadius: radius, style: .continuous)
        var tip = Path()
        tip.move(to: CGPoint(x: pointerX - half, y: body.minY))
        tip.addLine(to: CGPoint(x: pointerX, y: rect.minY))
        tip.addLine(to: CGPoint(x: pointerX + half, y: body.minY))
        tip.closeSubpath()
        path.addPath(tip)
        return path
    }
}
