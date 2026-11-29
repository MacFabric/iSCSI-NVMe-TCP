//
//  DetailParts.swift
//  What the main window's detail panes are built from: the header in Disk
//  Utility's manner, the capacity box, the grid of facts, a warning with
//  what to do, and the buttons at the foot.
//

import SwiftUI

/// The top of a detail pane, in Disk Utility's manner: a large icon, the
/// name, a line or two under it, and anything at the trailing edge.
struct DetailHeader<Lines: View, Trailing: View>: View {
    let symbol: String
    var isDimmed = false
    let title: String
    @ViewBuilder let lines: Lines
    @ViewBuilder let trailing: Trailing

    init(symbol: String, isDimmed: Bool = false, title: String,
         @ViewBuilder lines: () -> Lines, @ViewBuilder trailing: () -> Trailing) {
        self.symbol = symbol
        self.isDimmed = isDimmed
        self.title = title
        self.lines = lines()
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(isDimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                .frame(width: 56)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .textSelection(.enabled)
                lines
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension DetailHeader where Trailing == EmptyView {
    init(symbol: String, isDimmed: Bool = false, title: String, @ViewBuilder lines: () -> Lines) {
        self.init(symbol: symbol, isDimmed: isDimmed, title: title, lines: lines) { EmptyView() }
    }
}

/// A size in a box at the header's trailing edge, as Disk Utility shows a
/// disk's capacity.
struct CapacityBox: View {
    let bytes: UInt64

    var body: some View {
        let text = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        Text(text)
            .font(.title3.weight(.medium))
            .monospacedDigit()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.quaternary))
            .accessibilityLabel(String(localized: "Capacity \(text)"))
    }
}

/// The cells of a detail pane's grid of facts: a label, then its value.
@MainActor
enum DetailGrid {
    static func label(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .gridColumnAlignment(.leading)
    }

    static func value(_ text: String, monospaced: Bool = false) -> some View {
        Text(text)
            .font(monospaced ? .system(.body, design: .monospaced) : .body)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .gridColumnAlignment(.leading)
    }
}

/// Something about the selection worth stopping for, with what to do.
struct DetailWarning<Actions: View>: View {
    enum Kind {
        /// Something went wrong.
        case problem
        /// Something to do, not an error.
        case todo
        /// Worth knowing; nothing is wrong.
        case note
    }

    let kind: Kind
    let title: String
    var message: String?
    var suggestion: String?
    @ViewBuilder let actions: Actions

    init(_ kind: Kind = .problem, title: String, message: String? = nil,
         suggestion: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.kind = kind
        self.title = title
        self.message = message
        self.suggestion = suggestion
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(kind == .note ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                if let message { Text(message) }
                if let suggestion { Text(suggestion).foregroundStyle(.secondary) }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            Spacer(minLength: 8)
            actions
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var symbol: String {
        switch kind {
        case .problem: return "exclamationmark.triangle.fill"
        case .todo: return "exclamationmark.circle.fill"
        case .note: return "info.circle.fill"
        }
    }
}

extension DetailWarning where Actions == EmptyView {
    init(_ kind: Kind = .problem, title: String, message: String? = nil, suggestion: String? = nil) {
        self.init(kind, title: title, message: message, suggestion: suggestion) { EmptyView() }
    }
}

/// The buttons at the foot of a detail pane, trailing, as a sheet's are.
struct DetailButtons<Content: View>: View {
    @ViewBuilder let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            content
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
}
