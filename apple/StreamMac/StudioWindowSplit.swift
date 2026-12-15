import AppKit
import SwiftUI

/// AppKit owns the divider geometry shared by the panes and the title bar.
struct StudioWindowSplit<Sidebar: View, Canvas: View, Inspector: View, Transport: View>: NSViewControllerRepresentable {
    @Binding var scenesVisible: Bool
    @Binding var inspectorVisible: Bool
    var newScene: () -> Void
    var newFolder: () -> Void
    var sidebar: Sidebar
    var canvas: Canvas
    var inspector: Inspector
    var transport: Transport
    var onVisibilityTransitionFinished: () -> Void = {}

    func makeNSViewController(context: Context) -> StudioSplitController {
        let controller = StudioSplitController()
        updateNSViewController(controller, context: context)
        return controller
    }

    /// The columns always fill the space the window offers. Left to measure
    /// itself, the split reports the sum of its columns' current widths, so
    /// dragging a divider shrinks the whole view inside the window instead of
    /// trading width between two columns.
    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: StudioSplitController,
                      context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1440, height: 900))
    }

    func updateNSViewController(_ controller: StudioSplitController, context: Context) {
        let environment = context.environment
        controller.sidebarHost.rootView = AnyView(sidebar.environment(\.self, environment))
        controller.canvasHost.rootView = AnyView(canvas.environment(\.self, environment))
        controller.inspectorHost.rootView = AnyView(inspector.environment(\.self, environment))
        controller.transportHost.rootView = AnyView(transport.environment(\.self, environment))
        controller.newScene = newScene
        controller.newFolder = newFolder
        controller.setScenesVisible = { scenesVisible = $0 }
        controller.setInspectorVisible = { inspectorVisible = $0 }
        controller.onVisibilityTransitionFinished = onVisibilityTransitionFinished
        controller.updateVisibility(scenes: scenesVisible, inspector: inspectorVisible,
                                    reduceMotion: environment.studioReduceMotion)
    }
}

@MainActor
final class StudioSplitController: NSSplitViewController, NSToolbarDelegate {
    fileprivate let sidebarHost = NSHostingController(rootView: AnyView(EmptyView()))
    fileprivate let canvasHost = NSHostingController(rootView: AnyView(EmptyView()))
    fileprivate let inspectorHost = NSHostingController(rootView: AnyView(EmptyView()))
    fileprivate let transportHost = NSHostingView(rootView: AnyView(EmptyView()))
    fileprivate var newScene: () -> Void = {}
    fileprivate var newFolder: () -> Void = {}
    fileprivate var setScenesVisible: (Bool) -> Void = { _ in }
    fileprivate var setInspectorVisible: (Bool) -> Void = { _ in }
    fileprivate var onVisibilityTransitionFinished: () -> Void = {}

    private lazy var scenesItem = NSSplitViewItem(sidebarWithViewController: paneContainer(for: sidebarHost))
    private lazy var inspectorItem = NSSplitViewItem(inspectorWithViewController: paneContainer(for: inspectorHost))
    private var targetVisibility: (scenes: Bool, inspector: Bool)?
    /// Show and hide animations in flight. Their intermediate states are not
    /// the user collapsing a column by hand.
    private var visibilityChanges = 0
    private let studioToolbar = NSToolbar(identifier: "studio.window")
    private enum Item {
        static let scenes = NSToolbarItem.Identifier("studio.scenes")
        static let add = NSToolbarItem.Identifier("studio.add")
        static let sidebarDivider = NSToolbarItem.Identifier("studio.sidebarDivider")
        static let transport = NSToolbarItem.Identifier("studio.transport")
        static let inspectorDivider = NSToolbarItem.Identifier("studio.inspectorDivider")
        static let inspector = NSToolbarItem.Identifier("studio.inspector")
    }

    // The pane material fills the window. Its controls start below the title bar.
    private func paneContainer(for host: NSViewController) -> NSViewController {
        let pane = NSViewController()
        pane.view = NSView()
        pane.addChild(host)
        pane.view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        let guide = pane.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: guide.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
        ])
        return pane
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.autosaveName = "studio.window.columns"
        scenesItem.minimumThickness = 250
        scenesItem.maximumThickness = 320
        scenesItem.preferredThicknessFraction = 0.16
        scenesItem.canCollapse = true
        scenesItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        addSplitViewItem(scenesItem)
        let center = NSSplitViewItem(viewController: paneContainer(for: canvasHost))
        center.minimumThickness = 480
        center.holdingPriority = NSLayoutConstraint.Priority(249)
        addSplitViewItem(center)
        inspectorHost.sizingOptions = []
        inspectorItem.minimumThickness = 250
        inspectorItem.maximumThickness = NSSplitViewItem.unspecifiedDimension
        inspectorItem.preferredThicknessFraction = 0.21
        inspectorItem.canCollapse = true
        inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        addSplitViewItem(inspectorItem)
        studioToolbar.delegate = self
        studioToolbar.displayMode = .iconOnly
        studioToolbar.centeredItemIdentifiers = [Item.transport]
    }

    override func splitView(_ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
                            forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int) -> NSRect {
        let rect = super.splitView(splitView, effectiveRect: proposedEffectiveRect,
                                   forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        guard dividerIndex == 1, !inspectorItem.isCollapsed, !rect.isEmpty else { return rect }
        return rect.union(drawnRect.insetBy(dx: -4, dy: 0))
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.styleMask.insert(.fullSizeContentView)
        view.window?.titlebarAppearsTransparent = true
        view.window?.titlebarSeparatorStyle = .none
        view.window?.toolbarStyle = .unified
        view.window?.titleVisibility = .hidden
        view.window?.toolbar = studioToolbar
    }

    fileprivate func updateVisibility(scenes: Bool, inspector: Bool, reduceMotion: Bool) {
        loadViewIfNeeded()
        let previous = targetVisibility
        guard previous?.scenes != scenes || previous?.inspector != inspector else { return }
        targetVisibility = (scenes, inspector)
        visibilityChanges += 1
        if previous != nil, !reduceMotion, view.window?.isVisible == true {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                if previous?.scenes != scenes { scenesItem.animator().isCollapsed = !scenes }
                if previous?.inspector != inspector { inspectorItem.animator().isCollapsed = !inspector }
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.visibilityChanges -= 1
                    if self.visibilityChanges == 0 {
                        self.onVisibilityTransitionFinished()
                    }
                }
            })
        } else {
            scenesItem.isCollapsed = !scenes
            inspectorItem.isCollapsed = !inspector
            visibilityChanges -= 1
            if previous != nil, visibilityChanges == 0 {
                onVisibilityTransitionFinished()
            }
        }
        updateToolbar(scenes: scenes, inspector: inspector)
    }

    /// Dragging a divider to the window's edge collapses its column, and
    /// dragging back from the edge reopens it. The toolbar button, its tooltip
    /// and the saved setting follow what is on screen.
    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard visibilityChanges == 0, let target = targetVisibility, view.window?.isVisible == true,
              target.scenes == scenesItem.isCollapsed || target.inspector == inspectorItem.isCollapsed else { return }
        // Leave this layout pass before changing what the window shows.
        DispatchQueue.main.async { [weak self] in self?.adoptDraggedVisibility() }
    }

    private func adoptDraggedVisibility() {
        guard visibilityChanges == 0, let target = targetVisibility, view.window?.isVisible == true else { return }
        let actual = (scenes: !scenesItem.isCollapsed, inspector: !inspectorItem.isCollapsed)
        guard actual != target else { return }
        // Recorded first, so the change that comes back from the window's
        // state finds the columns already where it wants them.
        targetVisibility = actual
        updateToolbar(scenes: actual.scenes, inspector: actual.inspector)
        if actual.scenes != target.scenes { setScenesVisible(actual.scenes) }
        if actual.inspector != target.inspector { setInspectorVisible(actual.inspector) }
        onVisibilityTransitionFinished()
    }

    private func updateToolbar(scenes: Bool, inspector: Bool) {
        if view.window?.toolbar === studioToolbar {
            let addIndex = studioToolbar.items.firstIndex { $0.itemIdentifier == Item.add }
            if !scenes, let addIndex {
                studioToolbar.removeItem(at: addIndex)
            } else if scenes, addIndex == nil,
                      let divider = studioToolbar.items.firstIndex(where: { $0.itemIdentifier == Item.sidebarDivider }) {
                studioToolbar.insertItem(withItemIdentifier: Item.add, at: divider)
            }
        }
        for item in studioToolbar.items {
            switch item.itemIdentifier {
            case Item.scenes: item.toolTip = scenes ? "Hide Scenes" : "Show Scenes"
            case Item.inspector: item.toolTip = inspector ? "Hide Inspector" : "Show Inspector"
            default: break
            }
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.scenes, .flexibleSpace] + (scenesItem.isCollapsed ? [] : [Item.add]) + [Item.sidebarDivider, .flexibleSpace,
         Item.transport, .flexibleSpace, Item.inspectorDivider, .flexibleSpace, Item.inspector]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.scenes, .flexibleSpace, Item.add, Item.sidebarDivider, Item.transport, Item.inspectorDivider, Item.inspector]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Item.sidebarDivider || id == Item.inspectorDivider {
            return NSTrackingSeparatorToolbarItem(identifier: id, splitView: splitView,
                                                  dividerIndex: id == Item.sidebarDivider ? 0 : 1)
        }
        if id == Item.add {
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Add Scene or Folder"
            item.image = NSImage(systemSymbolName: "plus", accessibilityDescription: item.label)
            item.showsIndicator = false
            item.isBordered = true
            let menu = NSMenu()
            for (name, symbol, action) in [("New Scene", "rectangle.stack.badge.plus", #selector(addScene)),
                                           ("New Folder", "folder.badge.plus", #selector(addFolder))] {
                let command = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
                command.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                command.target = self
            }
            item.menu = menu
            return item
        }
        let item = NSToolbarItem(itemIdentifier: id)
        if id == Item.transport {
            item.label = "Recording and streaming controls"
            item.view = transportHost
            item.isBordered = false
            return item
        }
        guard id == Item.scenes || id == Item.inspector else { return nil }
        let scenes = id == Item.scenes
        item.label = scenes ? "Scenes Sidebar" : "Inspector"
        item.toolTip = scenes ? (scenesItem.isCollapsed ? "Show Scenes" : "Hide Scenes")
                              : (inspectorItem.isCollapsed ? "Show Inspector" : "Hide Inspector")
        item.image = NSImage(systemSymbolName: scenes ? "sidebar.left" : "sidebar.right",
                             accessibilityDescription: item.label)
        item.target = self
        item.action = scenes ? #selector(toggleScenes) : #selector(toggleChat)
        item.isBordered = true
        item.autovalidates = false
        return item
    }

    @objc private func toggleScenes() { setScenesVisible(!(targetVisibility?.scenes ?? !scenesItem.isCollapsed)) }
    @objc private func toggleChat() { setInspectorVisible(!(targetVisibility?.inspector ?? !inspectorItem.isCollapsed)) }
    @objc private func addScene() { newScene() }
    @objc private func addFolder() { newFolder() }
}
