//
//  OrphanDetailView.swift
//  An attached disk no target accounts for, on the right of the main
//  window: what it was attached as, and Detach.
//

import InitiatorShared
import SwiftUI

/// A disk this app attached that no target accounts for any more: attached
/// under a target's earlier address, name or LUN, or for a target since
/// removed. Detach is the one thing to do with it.
struct OrphanDetailView: View {
    @ObservedObject var model: AppModel
    let orphan: AttachmentSummary

    private var attachment: Attachment? { model.orphans.first { $0.tag == orphan.tag } }
    private var id: SidebarID { .orphan(tag: orphan.tag) }
    /// Detach as the toolbar and the sidebar offer it.
    private var commands: SidebarCommands { SidebarCommands(model: model, tree: model.tree) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(symbol: "externaldrive.badge.questionmark", title: orphan.title) {
                    if let attachment { Text(Self.subtitle(attachment)).lineLimit(2) }
                }
                Divider()
                if let attachment {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        GridRow {
                            DetailGrid.label(String(localized: "Device:"))
                            DetailGrid.value(attachment.device ?? "—", monospaced: attachment.device != nil)
                        }
                        if !attachment.volumePaths.isEmpty {
                            GridRow {
                                DetailGrid.label(String(localized: "Mounted at:"))
                                DetailGrid.value(attachment.volumePaths.joined(separator: ", "))
                            }
                        }
                    }
                }
                Text(String(localized: "Attached under a target's earlier address, name or LUN, or for a target that has since been removed."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DetailButtons {
                if model.busy.contains(orphan.tag) {
                    ProgressView().controlSize(.small)
                } else if commands.available(for: id).detach {
                    // Its click is the consent; one still in use is asked
                    // about on its own.
                    Button(String(localized: "Detach")) { commands.detach(id) }
                }
            }
        }
    }

    /// What it was attached as, from its mount source.
    private static func subtitle(_ orphan: Attachment) -> String {
        guard let unit = orphan.mountSource.flatMap(AutoAttachRun.mountedUnit) else {
            return orphan.hiddenPath
        }
        let what = orphan.volumePaths.isEmpty
            ? "\(unit.name) \(unit.isNVMe ? String(localized: "namespace") : "LUN") \(unit.unit)"
            : orphan.volumePaths.joined(separator: ", ")
        return "\(what) — \(unit.portal)"
    }
}
