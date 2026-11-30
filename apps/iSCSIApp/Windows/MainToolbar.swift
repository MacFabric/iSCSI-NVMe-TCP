//
//  MainToolbar.swift
//  Attach, Mount, Unmount and Detach, each enabled only when it applies to
//  the sidebar's selection (`ToolbarActions`). Mount and Unmount share one
//  button. The traffic window opens from the Window menu and the menu bar
//  drop-down, not from here.
//

import InitiatorShared
import SwiftUI

struct MainToolbar: ToolbarContent {
    let model: AppModel
    let selection: SidebarID?
    @Binding var sidebar: NavigationSplitViewVisibility

    init(model: AppModel, selection: SidebarID?, sidebar: Binding<NavigationSplitViewVisibility>) {
        self.model = model
        self.selection = selection
        _sidebar = sidebar
    }

    var body: some ToolbarContent {
        // Show Sidebar, at the leading edge, while the sidebar is hidden;
        // the sidebar's own Hide Sidebar is taken away meanwhile (MainWindow).
        if sidebar == .detailOnly {
            ToolbarItem(placement: .navigation) {
                SidebarToggle(visibility: $sidebar)
            }
        }
        // At the trailing end with each title under its glyph, as Disk
        // Utility has its own. The window's title holds the leading side:
        // with it removed these sat against the sidebar, and a flexible
        // spacer did not move them (test VM, builds 60.5 and 60.7). The
        // titles under the glyphs are the window's toolbar label style
        // (iSCSIApp.swift), so the labels here choose nothing.
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .attach)
        }
        // One button for both, as in Disk Utility: Unmount while anything
        // of the selection is mounted, Mount otherwise
        // (`ToolbarActions.showsUnmount`).
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .mountOrUnmount)
        }
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .detach)
        }
    }
}

/// Hide Sidebar and Show Sidebar, in place of the button the split view adds
/// by itself. That one is titled by macOS, and its Spanish title, "Ocultar
/// barra lateral", is wider than the room beside the window's buttons in a
/// sidebar near its minimum width, so it went into the toolbar's overflow
/// menu (test VM, build 60.9). This one's titles are the app's, short in
/// every language. Shown above the sidebar while it is visible, and at the
/// leading edge while it is hidden, where the system's own button goes.
struct SidebarToggle: View {
    @Binding var visibility: NavigationSplitViewVisibility

    var body: some View {
        let hidden = visibility == .detailOnly
        Button {
            withAnimation { visibility = hidden ? .all : .detailOnly }
        } label: {
            Label(hidden ? String(localized: "Show Sidebar") : String(localized: "Hide Sidebar"),
                  systemImage: "sidebar.left")
        }
        .help(hidden ? String(localized: "Show the sidebar") : String(localized: "Hide the sidebar"))
        // The whole phrase for VoiceOver, since the Spanish title is a bare
        // "Ocultar" or "Mostrar".
        .accessibilityLabel(hidden ? String(localized: "Show the sidebar")
                                   : String(localized: "Hide the sidebar"))
    }
}

/// One of the four. It observes the model itself: a toolbar item is drawn by
/// AppKit, and one whose enabled state was worked out in the toolbar's own
/// body kept the answer it was built with. On the test VM (build 60.2) Detach
/// stayed lit after a detach until something else redrew the toolbar.
private struct ActionButton: View {
    enum Kind { case attach, mountOrUnmount, mount, unmount, detach }

    @ObservedObject var model: AppModel
    let selection: SidebarID?
    let kind: Kind

    private func title(_ kind: Kind) -> String {
        switch kind {
        case .attach: String(localized: "Attach")
        case .mount, .mountOrUnmount: String(localized: "Mount")
        case .unmount: String(localized: "Unmount")
        case .detach: String(localized: "Detach")
        }
    }

    private func symbol(_ kind: Kind) -> String {
        switch kind {
        case .attach: "externaldrive.badge.plus"
        // Disk Utility's glyph, the same for both titles as it is there.
        case .mount, .unmount, .mountOrUnmount: "mount"
        case .detach: "eject"
        }
    }

    private func help(_ kind: Kind) -> String {
        switch kind {
        case .attach: String(localized: "Connect to the selected target and mount its volumes")
        case .mount, .mountOrUnmount: String(localized: "Mount the selected volume, or every unmounted volume of the selected target. A target that is not attached is attached first.")
        case .unmount: String(localized: "Unmount the selected volume, or every volume of the selected target. The disk stays attached.")
        case .detach: String(localized: "Eject the selected target's volumes and disconnect from it")
        }
    }

    var body: some View {
        let commands = SidebarCommands(model: model, tree: model.tree)
        let actions = commands.available(for: selection)
        let kind: Kind = self.kind == .mountOrUnmount
            ? (actions.showsUnmount ? .unmount : .mount) : self.kind
        let enabled = switch kind {
        case .attach: actions.attach
        case .mount, .mountOrUnmount: actions.mount
        case .unmount: actions.unmount
        case .detach: actions.detach
        }
        Button {
            guard let selection else { return }
            switch kind {
            case .attach: commands.attach(selection)
            case .mount, .mountOrUnmount: commands.mount(selection)
            case .unmount: commands.unmount(selection)
            case .detach: commands.detach(selection)
            }
        } label: {
            Label(title(kind), systemImage: symbol(kind))
        }
        .disabled(!enabled)
        .help(help(kind))
    }
}
