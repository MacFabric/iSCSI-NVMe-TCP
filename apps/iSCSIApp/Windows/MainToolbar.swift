//
//  MainToolbar.swift
//  Attach, Mount, Unmount and Detach, each enabled only when it applies to
//  the sidebar's selection (`ToolbarActions`), and Traffic at the trailing
//  end.
//

import InitiatorShared
import SwiftUI

struct MainToolbar: ToolbarContent {
    /// Not observed here: the window that builds this toolbar observes the
    /// model, and builds it again on every change.
    let model: AppModel
    let selection: SidebarID?

    init(model: AppModel, selection: SidebarID?) {
        self.model = model
        self.selection = selection
    }

    var body: some ToolbarContent {
        let commands = SidebarCommands(model: model, tree: model.tree)
        let actions = commands.available(for: selection)

        ToolbarItem(placement: .navigation) {
            button(String(localized: "Attach"), symbol: "externaldrive.badge.plus",
                   help: String(localized: "Connect to the selected target and mount its volumes"),
                   enabled: actions.attach) { commands.attach($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Mount"), symbol: "externaldrive.badge.checkmark",
                   help: String(localized: "Mount the selected volume, or every unmounted volume of the selected target"),
                   enabled: actions.mount) { commands.mount($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Unmount"), symbol: "externaldrive.badge.minus",
                   help: String(localized: "Unmount the selected volume, or every volume of the selected target. The disk stays attached."),
                   enabled: actions.unmount) { commands.unmount($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Detach"), symbol: "eject",
                   help: String(localized: "Eject the selected target's volumes and disconnect from it"),
                   enabled: actions.detach) { commands.detach($0) }
        }
        // At the trailing end, away from the four that act on the selection.
        ToolbarItem(placement: .automatic) {
            TrafficButton()
        }
    }

    private func button(_ title: String, symbol: String, help: String, enabled: Bool,
                        action: @escaping (SidebarID) -> Void) -> some View {
        Button {
            if let selection { action(selection) }
        } label: {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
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
            // Task 11 adds the scene, `Window(id: "traffic")`, and calls
            // `DockIcon.prepareForWindow()` first, as the main window's
            // openers do. Until then this opens nothing.
            openWindow(id: "traffic")
        } label: {
            Label(String(localized: "Traffic"), systemImage: "chart.xyaxis.line")
                .labelStyle(.titleAndIcon)
        }
        .help(String(localized: "Show the traffic chart"))
    }
}
