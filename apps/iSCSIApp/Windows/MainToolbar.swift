//
//  MainToolbar.swift
//  Attach, Mount, Unmount and Detach, each enabled only when it applies to
//  the sidebar's selection (`ToolbarActions`), and Traffic at the trailing
//  end.
//

import InitiatorShared
import SwiftUI

struct MainToolbar: ToolbarContent {
    let model: AppModel
    let selection: SidebarID?

    init(model: AppModel, selection: SidebarID?) {
        self.model = model
        self.selection = selection
    }

    var body: some ToolbarContent {
        // What pushes the five to the trailing edge. With the window's title
        // removed nothing else fills the leading side, and on the test VM
        // (build 60.5) they sat against the sidebar.
        ToolbarSpacer(.flexible, placement: .primaryAction)
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .attach)
        }
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .mount)
        }
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .unmount)
        }
        ToolbarItem(placement: .primaryAction) {
            ActionButton(model: model, selection: selection, kind: .detach)
        }
        // All five at the trailing end, as Disk Utility has its own, with
        // each title under its glyph: that is the window's toolbar label
        // style (iSCSIApp.swift), so the labels here choose nothing.
        ToolbarItem(placement: .primaryAction) {
            TrafficButton()
        }
    }
}

/// One of the four. It observes the model itself: a toolbar item is drawn by
/// AppKit, and one whose enabled state was worked out in the toolbar's own
/// body kept the answer it was built with. On the test VM (build 60.2) Detach
/// stayed lit after a detach until something else redrew the toolbar.
private struct ActionButton: View {
    enum Kind { case attach, mount, unmount, detach }

    @ObservedObject var model: AppModel
    let selection: SidebarID?
    let kind: Kind

    private var title: String {
        switch kind {
        case .attach: String(localized: "Attach")
        case .mount: String(localized: "Mount")
        case .unmount: String(localized: "Unmount")
        case .detach: String(localized: "Detach")
        }
    }

    private var symbol: String {
        switch kind {
        case .attach: "externaldrive.badge.plus"
        // Disk Utility's glyph. It has one button that changes its title;
        // here both are on show, so Unmount takes the filled one.
        case .mount: "mount"
        case .unmount: "mount.fill"
        case .detach: "eject"
        }
    }

    private var help: String {
        switch kind {
        case .attach: String(localized: "Connect to the selected target and mount its volumes")
        case .mount: String(localized: "Mount the selected volume, or every unmounted volume of the selected target. A target that is not attached is attached first.")
        case .unmount: String(localized: "Unmount the selected volume, or every volume of the selected target. The disk stays attached.")
        case .detach: String(localized: "Eject the selected target's volumes and disconnect from it")
        }
    }

    var body: some View {
        let commands = SidebarCommands(model: model, tree: model.tree)
        let actions = commands.available(for: selection)
        let enabled = switch kind {
        case .attach: actions.attach
        case .mount: actions.mount
        case .unmount: actions.unmount
        case .detach: actions.detach
        }
        Button {
            guard let selection else { return }
            switch kind {
            case .attach: commands.attach(selection)
            case .mount: commands.mount(selection)
            case .unmount: commands.unmount(selection)
            case .detach: commands.detach(selection)
            }
        } label: {
            Label(title, systemImage: symbol)
        }
        .disabled(!enabled)
        .help(help)
    }
}

/// Opens the traffic window.
private struct TrafficButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            TrafficWindow.open(with: openWindow)
        } label: {
            Label(String(localized: "Traffic"), systemImage: "chart.xyaxis.line")
        }
        .help(String(localized: "Show the traffic chart"))
    }
}
