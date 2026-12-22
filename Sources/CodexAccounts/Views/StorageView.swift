import AppKit
import SwiftUI

struct StorageView: View {
    @EnvironmentObject private var store: AccountStore
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [ProfileStorage.Usage] = []
    @State private var expanded = Set<UUID>()
    @State private var eligible = Set<UUID>()
    @State private var pending: ProfileStorage.Usage?
    @State private var alert: String?
    @State private var busy = true
    @State private var refreshID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.string("storage.title")).font(.headline)
                if !rows.isEmpty, rows.allSatisfy({ $0.bytes != nil }) {
                    Text(L10n.format("storage.total", size(rows.compactMap(\.bytes).reduce(0, +))))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L10n.string("storage.refresh")) { refreshID = UUID() }.disabled(busy)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider() }
                        VStack(alignment: .leading, spacing: 8) {
                            profileRow(row)
                            if let total = row.bytes, total > 0 { details(row, total: total) }
                        }.padding(14)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
            .overlay {
                if rows.isEmpty {
                    Text(L10n.string(busy ? "storage.scanning" : "storage.empty")).foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Text(L10n.string("storage.note")).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L10n.string("done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 610, height: 500)
        .background(Theme.canvas)
        .onExitCommand { dismiss() }
        .task(id: refreshID) { await reload() }
        .alert(L10n.string("storage.confirm"), isPresented: presented($pending), presenting: pending) { row in
            Button(L10n.string("cancel"), role: .cancel) { }
            Button(L10n.string("storage.trash"), role: .destructive) {
                busy = true
                Task { await retire(row) }
            }
        } message: { row in
            Text(L10n.format("storage.warning", row.id.uuidString.lowercased(), size(row.bytes)))
        }
        .alert(L10n.string("error.title"), isPresented: presented($alert)) {
            Button(L10n.string("ok"), role: .cancel) { }
        } message: { Text(alert ?? "") }
    }

    private func presented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private func size(_ bytes: Int64?) -> String {
        bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? L10n.string("storage.unknown")
    }

    private func profileRow(_ row: ProfileStorage.Usage) -> some View {
        let account = store.accounts.first { $0.id == row.id }
        let active = store.runningIDs.contains(row.id) || store.launchingIDs.contains(row.id)
        let removable = eligible.contains(row.id) && account == nil && !active && !store.storageReadOnly
        return HStack(spacing: 12) {
            if let account { AccountAvatar(account: account, size: 32) }
            else { Image(systemName: "folder").font(.title2).frame(width: 32).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(account?.name ?? L10n.string(store.storageReadOnly ? "storage.unknown" : "storage.unlisted"))
                        .lineLimit(1).fontWeight(.medium)
                    if active { TinyLabel(text: L10n.string(store.launchingIDs.contains(row.id) ? "opening" : "running")) }
                    else if !row.complete || (account == nil && !removable) { TinyLabel(text: L10n.string("storage.protected")) }
                }
                Text(row.id.uuidString.lowercased()).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
            }
            Spacer()
            Text(size(row.bytes)).monospacedDigit().fontWeight(.medium).fixedSize()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([store.paths.profile(row.id)])
            } label: { Label(L10n.string("storage.reveal"), systemImage: "folder") }
                .help(L10n.string("storage.reveal"))
            Button(role: .destructive) { pending = row } label: {
                Label(L10n.string("storage.trash"), systemImage: "trash")
            }.disabled(!removable || busy).help(L10n.string("storage.trash"))
        }.labelStyle(.iconOnly).buttonStyle(.borderless)
    }

    private func details(_ row: ProfileStorage.Usage, total: Int64) -> some View {
        let open = Binding(get: { expanded.contains(row.id) }, set: { value in
            if value { expanded.insert(row.id) } else { expanded.remove(row.id) }
        })
        let items = row.breakdown.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key.rawValue < $1.key.rawValue : $0.value > $1.value
        }
        return DisclosureGroup(isExpanded: open) {
            VStack(spacing: 6) {
                ForEach(items, id: \.key) { category, bytes in
                    HStack(spacing: 12) {
                        Text(L10n.string("storage.category." + category.rawValue))
                            .frame(width: 190, alignment: .leading)
                        GeometryReader { bar in
                            Capsule().fill(.quaternary)
                                .overlay(alignment: .leading) {
                                    Capsule().fill(category == .updates ? Color.orange : Color.accentColor)
                                        .frame(width: max(1, bar.size.width * CGFloat(bytes) / CGFloat(total)))
                                }
                        }.frame(height: 5).accessibilityHidden(true)
                        Text(size(bytes)).monospacedDigit().frame(width: 86, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }.font(.system(size: 12)).padding(.top, 6)
        } label: {
            HStack {
                Text(L10n.string("storage.details"))
                Spacer()
                if let count = row.refreshes, count > 0 {
                    Label(L10n.format("storage.updates", count, size(row.refreshBytes)),
                          systemImage: count > 1 ? "exclamationmark.triangle" : "square.stack")
                        .foregroundStyle(count > 1 ? Color.orange : Color.secondary)
                }
            }.font(.callout)
        }
    }

    @MainActor private func reload() async {
        busy = true
        eligible = []
        defer { busy = false }
        guard !store.isDemo else { return }
        do {
            let firstScan = rows.isEmpty
            rows = try await ProfileStorage.scan(paths: store.paths)
            expanded.formIntersection(rows.map(\.id))
            if firstScan, let first = rows.first { expanded.insert(first.id) }
            for row in rows where row.complete && !store.accounts.contains(where: { $0.id == row.id }) {
                if !store.storageReadOnly && store.canRetireProfile(row.id) { eligible.insert(row.id) }
            }
        } catch is CancellationError { return }
        catch { rows = []; alert = error.localizedDescription }
    }

    @MainActor private func retire(_ row: ProfileStorage.Usage) async {
        do {
            try await ProfileStorage.trash(row, paths: store.paths, canRetire: store.canRetireProfile)
        } catch { alert = L10n.string("storage.changed") }
        await reload()
    }
}
