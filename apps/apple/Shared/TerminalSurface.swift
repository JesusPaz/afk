import SwiftUI
import SwiftTerm
import AFKCore

#if os(macOS)
typealias PlatformView = NSView
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont

final class FileDropTerminalView: TerminalView {
    var acceptsFileInput: (() -> Bool)?
    var fileInput: ((String) -> Void)?
    // Every session's pane is stacked in the same place, so only the visible one may
    // claim a drag; an invisible pane on top would otherwise swallow and reject it.
    var acceptsDrops = false {
        didSet {
            guard acceptsDrops != oldValue else { return }
            if acceptsDrops { registerForDraggedTypes([.fileURL]) } else { unregisterDraggedTypes() }
        }
    }

    func droppedPaths(_ pasteboard: NSPasteboard) -> String? {
        guard acceptsFileInput?() == true,
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return nil }
        var paths: [String] = []
        for url in urls {
            let path = url.path
            // Terminal controls are interpreted before the shell can honor quoting.
            guard url.isFileURL, !path.isEmpty,
                  !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
            paths.append("'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'")
        }
        let text = paths.joined(separator: " ") + " "
        guard text.utf8.count <= 16 * 1024 else { return nil }
        return text
    }

    @discardableResult func receiveFiles(_ pasteboard: NSPasteboard) -> Bool {
        guard let text = droppedPaths(pasteboard), let fileInput else { return false }
        fileInput(text)
        window?.makeFirstResponder(self)
        return true
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedPaths(sender.draggingPasteboard) == nil ? [] : .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { droppedPaths(sender.draggingPasteboard) != nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { receiveFiles(sender.draggingPasteboard) }
}

private final class TerminalStage: NSView {
    override var isFlipped: Bool { true }
}
#else
typealias PlatformView = UIView
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont

/// The phone types through its native input bar, which keeps iOS dictation reliable.
/// A tap on the terminal asks for that bar instead of SwiftTerm's own keyboard.
final class PhoneTerminalView: TerminalView {
    var keyboardRequested: (() -> Void)?
    override func becomeFirstResponder() -> Bool { keyboardRequested?(); return false }
}
#endif

/// The renderer keeps the authoritative grid. Only the surrounding viewport proposes sizes.
@MainActor
final class TerminalContainer: PlatformView {
    let terminal: TerminalView
    var viewportChanged: ((TerminalSize) -> Void)?
    private var cell = CGSize.zero
    private var extraWidth: CGFloat = 0
    #if os(macOS)
    private let scroll = NSScrollView()
    private let stage = TerminalStage()
    private let panel = TerminalStage()
    private let caption = NSTextField(labelWithString: L10n.text("Vista compartida"))
    private let deviceIcon = NSImageView()
    var observing = false { didSet { arrangePanel() } }
    override var isFlipped: Bool { true }
    #else
    private let scroll = UIScrollView()
    static let fontSizeKey = "terminalFontSize"
    static let fontSizes: ClosedRange<CGFloat> = 8...22
    private var pinchStart: CGFloat = 0
    #endif

    override init(frame: CGRect) {
        #if os(macOS)
        terminal = FileDropTerminalView(frame: .zero, font: AFKStyle.terminalFont)
        #else
        let saved = UserDefaults.standard.object(forKey: Self.fontSizeKey) as? Double
        let size = saved.map { min(Self.fontSizes.upperBound, max(Self.fontSizes.lowerBound, CGFloat($0))) } ?? AFKStyle.terminalFontSize
        terminal = PhoneTerminalView(frame: .zero, font: .monospacedSystemFont(ofSize: size, weight: .regular))
        #endif
        super.init(frame: frame)
        apply(colors: Look.Terminal())
        // Measure the library's actual cell metrics before any session data is rendered.
        (cell, extraWidth) = Self.measure(terminal)
        terminal.getTerminal().changeScrollback(10_000)
        addSubview(scroll)
        #if os(macOS)
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = stage
        stage.addSubview(panel)
        panel.addSubview(terminal)
        panel.addSubview(caption)
        panel.addSubview(deviceIcon)
        panel.wantsLayer = true
        caption.font = .systemFont(ofSize: 12, weight: .medium)
        deviceIcon.image = NSImage(systemSymbolName: "rectangle.portrait", accessibilityDescription: L10n.text("Vista estrecha"))
        #else
        scroll.addSubview(terminal)
        scroll.contentInsetAdjustmentBehavior = .never
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        #endif
        fitRenderer()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// The person's colors, and on the Mac their font. The phone keeps the size chosen by pinching.
    var look = Look.Terminal() {
        didSet {
            guard look != oldValue else { return }
            apply(colors: look)
            #if os(macOS)
            let font = AFKStyle.terminalFont(look)
            if font != terminal.font { setFont(font); needsLayout = true }
            #endif
        }
    }
    private var foreground = AFKStyle.terminalForeground
    private var background = AFKStyle.terminalBackground
    private var systemCaret: PlatformColor?
    private func apply(colors look: Look.Terminal) {
        background = look.background.flatMap(Color.init(hex:)) ?? AFKStyle.terminalBackground
        foreground = look.foreground.flatMap(Color.init(hex:)) ?? AFKStyle.terminalForeground
        terminal.nativeBackgroundColor = .init(background)
        terminal.nativeForegroundColor = .init(foreground)
        if systemCaret == nil { systemCaret = terminal.caretColor }
        if let caret = look.cursor.flatMap(Color.init(hex:)).map(PlatformColor.init) ?? systemCaret, caret != terminal.caretColor { terminal.caretColor = caret }
        // The default palette is already in place; installing one redraws everything.
        if look.ansi != installedColors {
            installedColors = look.ansi
            let colors = look.ansi?.compactMap(SessionGroup.rgb).map {
                SwiftTerm.Color(red: UInt16($0 >> 16 & 255) * 257, green: UInt16($0 >> 8 & 255) * 257, blue: UInt16($0 & 255) * 257)
            }
            terminal.installColors(colors ?? SwiftTerm.Color.defaultInstalledColors)
        }
        #if os(macOS)
        caption.textColor = NSColor(foreground).withAlphaComponent(0.8)
        deviceIcon.contentTintColor = caption.textColor
        #endif
    }
    private var installedColors: [String]?
    /// Changes only the rendering; the grid keeps its size until the viewport proposes another.
    private func setFont(_ font: PlatformFont) {
        (cell, extraWidth) = Self.measure(TerminalView(frame: .zero, font: font))
        let grid = terminal.getTerminal()
        let columns = grid.cols, rows = grid.rows
        // Size the frame for the same grid first so SwiftTerm's font change does not reflow it.
        terminal.frame.size = CGSize(width: CGFloat(columns) * cell.width + extraWidth + 0.01, height: CGFloat(rows) * cell.height + 0.01)
        terminal.font = font
        if grid.cols != columns || grid.rows != rows { terminal.resize(cols: columns, rows: rows) }
        fitRenderer()
    }
    private static func measure(_ view: TerminalView) -> (cell: CGSize, extraWidth: CGFloat) {
        view.resize(cols: 80, rows: 24)
        let first = view.getOptimalFrameSize().size
        view.resize(cols: 81, rows: 24)
        let cell = CGSize(width: view.getOptimalFrameSize().width - first.width, height: first.height / 24)
        view.resize(cols: 80, rows: 24)
        return (cell, first.width - 80 * cell.width)
    }
    func fitRenderer() {
        var frame = terminal.getOptimalFrameSize()
        // Avoid floating-point truncation losing a column during native layout.
        frame.size.width += 0.01; frame.size.height += 0.01
        terminal.frame = frame
        #if os(macOS)
        arrangePanel()
        #else
        terminal.setNeedsLayout(); terminal.layoutIfNeeded()
        scroll.contentSize = frame.size
        #endif
    }
    #if os(iOS)
    func setFontSize(_ size: CGFloat) {
        let size = min(Self.fontSizes.upperBound, max(Self.fontSizes.lowerBound, size.rounded()))
        guard size != terminal.font.pointSize else { return }
        setFont(.monospacedSystemFont(ofSize: size, weight: .regular))
        if followingLatest { revealLatestRows() }
        setNeedsLayout()
    }
    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began: pinchStart = terminal.font.pointSize
        case .changed: setFontSize(pinchStart * gesture.scale)
        case .ended: UserDefaults.standard.set(Double(terminal.font.pointSize), forKey: Self.fontSizeKey)
        default: break
        }
    }
    var followingLatest = false
    func revealLatestRows() {
        // An observer can receive a Mac grid taller than the phone. SwiftTerm's
        // own scroll position does not move this outer viewport.
        scroll.contentOffset.y = max(0, scroll.contentSize.height - scroll.bounds.height)
    }
    #endif
    #if os(macOS)
    private func arrangePanel() {
        let size = terminal.frame.size
        let framed = observing && size.width + 80 < bounds.width
        let inset: CGFloat = framed ? 16 : 0
        let header: CGFloat = framed ? 44 : 0
        let top: CGFloat = framed ? 24 : 0
        let panelSize = CGSize(width: size.width + inset * 2, height: size.height + header + inset)
        stage.frame = CGRect(x: 0, y: 0, width: max(bounds.width, panelSize.width), height: max(bounds.height, panelSize.height + top * 2))
        // Only another device's grid can stay larger than the window. Otherwise macOS could show
        // permanent sliders around the terminal, for example when a mouse is connected.
        scroll.hasHorizontalScroller = observing && stage.frame.width > bounds.width
        scroll.hasVerticalScroller = observing && stage.frame.height > bounds.height
        panel.frame = CGRect(x: framed ? floor((stage.bounds.width - panelSize.width) / 2) : 0,
                             y: top, width: panelSize.width, height: panelSize.height)
        terminal.setFrameOrigin(CGPoint(x: inset, y: header))
        panel.layer?.cornerRadius = framed ? 18 : 0
        panel.layer?.borderWidth = framed ? 1 : 0
        panel.layer?.borderColor = NSColor(foreground).withAlphaComponent(0.18).cgColor
        panel.layer?.backgroundColor = NSColor(background).cgColor
        caption.isHidden = !framed; deviceIcon.isHidden = !framed
        deviceIcon.frame = CGRect(x: 16, y: 14, width: 14, height: 16)
        caption.frame = CGRect(x: 38, y: 13, width: max(0, panelSize.width - 54), height: 18)
    }
    #endif
    private func layoutViewport() {
        scroll.frame = bounds
        #if os(macOS)
        arrangePanel()
        #else
        if followingLatest { revealLatestRows() }
        #endif
        guard cell.width > 0, cell.height > 0, bounds.width > extraWidth, bounds.height > 0 else { return }
        let columns = min(400, max(2, Int((bounds.width - extraWidth) / cell.width)))
        let rows = min(200, max(2, Int(bounds.height / cell.height)))
        viewportChanged?(TerminalSize(columns: columns, rows: rows))
    }
    #if os(macOS)
    override func layout() { super.layout(); layoutViewport() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); layoutViewport() }
    #endif
}

#if os(iOS)
extension TerminalContainer: UIGestureRecognizerDelegate {
    // Two fingers also start the terminal's pan; both must see the pinch.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif

@MainActor
final class TerminalCoordinator: NSObject, @preconcurrency TerminalViewDelegate {
    let feed: TerminalFeed
    var input: (Data) -> Void
    var resize: (TerminalSize) -> Void
    var editable: Bool
    var keyboardRequested: (() -> Void)?
    var observation: UUID?
    private var replaying = false
    private var attaching = false
    var active = true { didSet { if !active { cancelApplicationScroll() } } }
    private var presentationStart: UInt64?
    private var scrollTranslation: CGFloat = 0
    private var applicationScrollSteps = 0
    private var applicationScrollTask: Task<Void, Never>?
    private func cancelApplicationScroll() {
        applicationScrollTask?.cancel(); applicationScrollTask = nil; applicationScrollSteps = 0
    }
    private func queueApplicationScroll(_ lines: Int) {
        if lines != 0 && (lines > 0) != (applicationScrollSteps > 0) { applicationScrollSteps = 0 }
        applicationScrollSteps = max(-64, min(64, applicationScrollSteps + lines))
        guard applicationScrollTask == nil, applicationScrollSteps != 0 else { return }
        drainApplicationScroll()
        applicationScrollTask = Task { [weak self] in
            while true {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self else { return }
                guard self.active, self.applicationScrollSteps != 0 else {
                    self.applicationScrollTask = nil; return
                }
                self.drainApplicationScroll()
            }
        }
    }
    private func drainApplicationScroll() {
        let steps = max(-8, min(8, applicationScrollSteps))
        applicationScrollSteps -= steps
        if feed.onApplicationScroll?(steps) != true { cancelApplicationScroll() }
    }
    private var proposed: TerminalSize?
    private var pending: DispatchWorkItem?
    init(feed: TerminalFeed, editable: Bool, input: @escaping (Data) -> Void, resize: @escaping (TerminalSize) -> Void) {
        self.feed = feed; self.input = input; self.editable = editable; self.resize = resize
    }
    func attach(_ container: TerminalContainer) {
        let view = container.terminal
        view.terminalDelegate = self
        feed.onCancelApplicationScroll = { [weak self] in self?.cancelApplicationScroll() }
        #if os(macOS)
        if let fileTerminal = view as? FileDropTerminalView {
            fileTerminal.acceptsFileInput = { [weak self] in
                guard let self else { return false }
                return self.active && self.editable && !self.replaying && !self.attaching && !self.feed.isRestoringHistory
            }
            fileTerminal.fileInput = { [weak self, weak view] text in
                guard let self, let view else { return }
                let paste = view.getTerminal().bracketedPasteMode ? "\u{1b}[200~" + text + "\u{1b}[201~" : text
                self.send(source: view, data: Array(paste.utf8)[...])
            }
        }
        #endif
        #if os(iOS)
        view.alwaysBounceVertical = true
        view.panGestureRecognizer.addTarget(self, action: #selector(historyPan(_:)))
        (view as? PhoneTerminalView)?.keyboardRequested = { [weak self] in
            guard let self, self.active, self.editable else { return }
            self.keyboardRequested?()
        }
        #endif
        container.viewportChanged = { [weak self] size in
            guard let self, size != self.proposed else { return }
            self.proposed = size; self.pending?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.resize(size) }
            self.pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
        }
        attaching = true
        defer { attaching = false }
        let restoreHistory = true
        observation = feed.observe(replayHistory: restoreHistory) { [weak self, weak container] events, reset in
            guard let self, let container else { return }
            let view = container.terminal
            if self.feed.presentationStart == nil { self.cancelApplicationScroll() }
            #if os(iOS)
            container.followingLatest = self.feed.presentationStart != nil && self.feed.followingPresentation
            // UIKit momentum can move the visible viewport without advancing SwiftTerm's yDisp.
            let rowHeight = view.getOptimalFrameSize().height / CGFloat(view.getTerminal().rows)
            let lastTop = max(0, Int((view.contentSize.height / rowHeight).rounded()) - view.getTerminal().rows)
            let visibleTop = min(lastTop, Int((max(0, view.contentOffset.y) + 0.01) / rowHeight))
            #else
            let visibleTop = max(0, view.getTerminal().buffer.yDisp)
            #endif
            let previousTop = self.presentationStart.map { $0 + UInt64(visibleTop) }
            self.replaying = reset
            if reset {
                view.getTerminal().resetToInitialState()
                #if os(macOS)
                view.resize(cols: 80, rows: 24); container.fitRenderer()
                #endif
            }
            for event in events {
                if let size = event.size {
                    view.resize(cols: size.columns, rows: size.rows); container.fitRenderer()
                }
                if let data = event.data { view.feed(byteArray: Array(data)[...]) }
            }
            if let start = self.feed.presentationStart {
                self.presentationStart = start
                if self.feed.followingPresentation {
                    view.scroll(toPosition: 1)
                    #if os(iOS)
                    container.revealLatestRows()
                    #endif
                }
                else if let previousTop {
                    view.scrollTo(row: Int(previousTop > start ? previousTop - start : 0))
                    #if os(iOS)
                    // SwiftTerm leaves the offset to UIKit while a drag is active; a new page
                    // must still shift that offset to keep the same archived row under the finger.
                    view.contentOffset.y = CGFloat(view.getTerminal().buffer.yDisp) * rowHeight
                    #endif
                }
            }
            self.replaying = false
        }
    }
    func detach() { active = false; cancelApplicationScroll(); feed.onCancelApplicationScroll = nil; pending?.cancel(); if let observation { feed.remove(observation) } }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { if active && editable && !replaying && !attaching && !feed.isRestoringHistory { input(Data(data)) } }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {
        guard !replaying, !attaching, feed.presentationStart != nil else { return }
        if position <= 0.15 { feed.onHistoryEdge?(true) }
        else if position >= 0.85 { feed.onHistoryEdge?(false) }
    }
    #if os(iOS)
    @objc func historyPan(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began { scrollTranslation = 0; cancelApplicationScroll() }
        if gesture.state == .cancelled || gesture.state == .failed { cancelApplicationScroll(); return }
        guard !replaying, !attaching, (gesture.state == .changed || gesture.state == .ended),
              let view = gesture.view as? TerminalView, feed.presentationStart != nil else { return }
        let motion = gesture.translation(in: view)
        guard abs(motion.y) > abs(motion.x), abs(motion.y) > 12 else { return }
        let lines = Int((motion.y - scrollTranslation) / 24)
        if feed.onApplicationScroll?(0) == true {
            scrollTranslation += CGFloat(lines) * 24
            queueApplicationScroll(lines)
            // Application history has no UIKit momentum, so a flick carries on as extra wheel steps.
            if gesture.state == .ended { queueApplicationScroll(Int(gesture.velocity(in: view).y / 150)) }
            return
        }
        // Ask for the next page while a couple of screens remain, not at the very edge.
        let margin = view.bounds.height * 2
        if motion.y > 0 && view.contentOffset.y < margin { feed.onHistoryEdge?(true) }
        if motion.y < 0 && view.contentOffset.y + view.bounds.height >= view.contentSize.height - margin { feed.onHistoryEdge?(false) }
    }
    #endif
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        #if os(macOS)
        // SwiftTerm only reports a link on ⌘-click; a plain click keeps selecting text.
        if let url = Self.openableLink(link) { NSWorkspace.shared.open(url) }
        #endif
    }
    /// Terminal output is untrusted, so only web and mail links leave the terminal.
    /// File URLs and custom schemes could launch apps or scripts on this Mac.
    static func openableLink(_ link: String) -> URL? {
        guard let url = URL(string: link) ?? link.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:)),
              let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false ? url : nil
        // Only the address: a query could prefill cc, bcc or attachments in the mail client.
        case "mailto":
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), !parts.path.isEmpty else { return nil }
            parts.query = nil; parts.fragment = nil
            return parts.url
        default: return nil
        }
    }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}
}

#if os(macOS)
struct TerminalSurface: NSViewRepresentable {
    let feed: TerminalFeed
    let editable: Bool
    let input: (Data) -> Void
    let resize: (TerminalSize) -> Void
    var look = Look.Terminal()
    var active = true
    func makeCoordinator() -> TerminalCoordinator { TerminalCoordinator(feed: feed, editable: editable, input: input, resize: resize) }
    func makeNSView(context: Context) -> TerminalContainer {
        let view = TerminalContainer(frame: .zero)
        view.observing = !editable; view.look = look
        context.coordinator.attach(view)
        context.coordinator.active = active
        (view.terminal as? FileDropTerminalView)?.acceptsDrops = active
        if active { DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            if coordinator?.active == true { view.window?.makeFirstResponder(view.terminal) }
        } }
        return view
    }
    func updateNSView(_ view: TerminalContainer, context: Context) {
        let gainedControl = active && (!context.coordinator.active || (editable && !context.coordinator.editable))
        context.coordinator.active = active
        (view.terminal as? FileDropTerminalView)?.acceptsDrops = active
        if !active, view.window?.firstResponder === view.terminal { view.window?.makeFirstResponder(nil) }
        view.observing = !editable; view.look = look
        context.coordinator.editable = editable
        context.coordinator.input = input; context.coordinator.resize = resize
        if gainedControl { DispatchQueue.main.async { [weak coordinator = context.coordinator] in
            if coordinator?.active == true { view.window?.makeFirstResponder(view.terminal) }
        } }
    }
    static func dismantleNSView(_ view: TerminalContainer, coordinator: TerminalCoordinator) { coordinator.detach() }
}
#else
struct TerminalSurface: UIViewRepresentable {
    let feed: TerminalFeed
    let editable: Bool
    let input: (Data) -> Void
    let resize: (TerminalSize) -> Void
    var look = Look.Terminal()
    var active = true
    var keyboardRequested: (() -> Void)?
    func makeCoordinator() -> TerminalCoordinator { TerminalCoordinator(feed: feed, editable: editable, input: input, resize: resize) }
    func makeUIView(context: Context) -> TerminalContainer {
        let view = TerminalContainer(frame: .zero)
        view.look = look
        context.coordinator.active = active
        context.coordinator.keyboardRequested = keyboardRequested
        context.coordinator.attach(view); return view
    }
    func updateUIView(_ view: TerminalContainer, context: Context) {
        view.look = look
        context.coordinator.active = active; context.coordinator.keyboardRequested = keyboardRequested
        context.coordinator.editable = editable; context.coordinator.input = input; context.coordinator.resize = resize
        if (!active || !editable) && view.terminal.isFirstResponder { _ = view.terminal.resignFirstResponder() }
    }
    static func dismantleUIView(_ view: TerminalContainer, coordinator: TerminalCoordinator) { coordinator.detach() }
}
#endif

#if os(macOS)
struct HistoryRecordingStatus: View {
    @ObservedObject var feed: TerminalFeed
    var body: some View {
        if let error = feed.historyError {
            Label(L10n.text("No se está guardando el historial") + ": " + error, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.red).padding(8)
        }
    }
}

struct SavedTerminalHistory: View {
    let active: Set<String>
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [TerminalHistory.Entry] = []
    @State private var selected: String?
    @State private var error: String?
    @State private var deleting: TerminalHistory.Entry?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.text("Historial guardado")).font(.headline)
                Spacer()
                Button(L10n.text("Cerrar")) { dismiss() }
            }.padding()
            HSplitView {
                List(selection: $selected) {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading) {
                            HStack {
                                SessionGroupMark(group: entry.group)
                                Text(entry.name)
                            }
                            if let group = entry.group { Text(group.name).font(.caption).foregroundStyle(.secondary) }
                            if let context = entry.context { Text(context).font(.caption).foregroundStyle(.secondary) }
                            Text(entry.created.formatted()).font(.caption).foregroundStyle(.secondary)
                        }.tag(entry.id)
                    }
                }.frame(minWidth: 200, idealWidth: 240)
                if let entry = entries.first(where: { $0.id == selected }) {
                    VStack {
                        RecordedTerminal(entry: entry).id(entry.id)
                        HStack {
                            Text(L10n.text("Grabación local · no ejecuta comandos")).font(.caption)
                            Spacer()
                            Button(L10n.text("Eliminar historial…"), role: .destructive) { deleting = entry }
                                .disabled(active.contains(entry.id))
                        }.padding()
                    }
                } else {
                    Text(L10n.text("Selecciona una sesión guardada")).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let error { Text(error).foregroundStyle(.red).padding() }
        }
        .frame(minWidth: 850, minHeight: 600)
        .onAppear { refresh() }
        .confirmationDialog(L10n.text("¿Eliminar este historial definitivamente?"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        )) {
            Button(L10n.text("Eliminar"), role: .destructive) {
                guard let deleting, !active.contains(deleting.id) else { return }
                do { try TerminalHistory.delete(deleting); self.deleting = nil; selected = nil; refresh() }
                catch { self.error = error.localizedDescription }
            }
        }
    }
    private func refresh() {
        do { entries = try TerminalHistory.entries(root: TerminalHistory.defaultDirectory) }
        catch { self.error = error.localizedDescription }
    }
}

private struct RecordedTerminal: View {
    let entry: TerminalHistory.Entry
    @StateObject private var feed = TerminalFeed()
    @State private var position = 1.0
    @State private var target = 1.0
    @State private var length: UInt64 = 0
    @State private var loading = false
    @State private var error: String?
    var body: some View {
        VStack {
            TerminalCanvas(feed: feed, editable: false, input: { _ in }, resize: { _ in })
            HStack {
                Button { seek(max(0, target - step)) } label: { Image(systemName: "backward.end") }
                Slider(value: $position, in: 0...1) { editing in if !editing { target = position } }
                    .accessibilityLabel(L10n.text("Posición en el historial"))
                Button { seek(min(1, target + step)) } label: { Image(systemName: "forward.end") }
                Text(position, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }.padding(.horizontal)
            Text(L10n.text("Usa la barra para recorrer toda la grabación; desplázate en la terminal para ver las líneas cercanas."))
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            if loading { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .task(id: target) {
            loading = true; error = nil
            defer { loading = false }
            _ = feed.reset([], sequence: 0)
            do {
                let reader = try TerminalHistory.Reader(entry)
                length = reader.length
                let stop = UInt64(Double(length) * target)
                while reader.offset < stop {
                    try Task.checkCancellation()
                    for event in try reader.next(maxBytes: 8 * 1024) {
                        if let size = event.size { feed.resize(size) }
                        if let data = event.data { feed.append(data) }
                    }
                    // Yield between bounded batches so seeking a large recording remains cancellable.
                    try await Task.sleep(for: .milliseconds(1))
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
    private var step: Double { length == 0 ? 1 : min(1, 8 * 1024 / Double(length)) }
    private func seek(_ value: Double) { position = value; target = value }
}
#endif
