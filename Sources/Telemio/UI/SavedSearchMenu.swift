import SwiftUI

struct SavedSearchMenu: View {
    let current: SearchPreset
    let restore: (SearchPreset) -> Void
    @Binding var message: String
    @State private var saved: [SearchPreset] = []
    @State private var selected: UUID?
    @State private var pending: SearchPreset?
    @State private var deleting = false
    @State private var busy = true
    private let store = SavedSearchStore()

    var body: some View {
        Menu("Saved") {
            Button("Save new search…") {
                pending = current
                deleting = false
            }.disabled(saved.count >= SavedSearchStore.capacity || !current.valid || current.query.unsupported != nil)
            if let selected, let original = saved.first(where: { $0.id == selected }) {
                Button("Update selected search…") {
                    var edited = current
                    edited.id = selected
                    pending = edited
                    deleting = false
                }.disabled(!current.valid || current.query.unsupported != nil)
                Button("Delete selected search…", role: .destructive) {
                    pending = original
                    deleting = true
                }
            }
            if !saved.isEmpty {
                Divider()
                ForEach(saved) { item in
                    Button {
                        selected = item.id
                        restore(item)
                    } label: {
                        Label(item.text.isEmpty ? item.query.explanation : String(item.text.prefix(70)),
                              systemImage: selected == item.id ? "checkmark" : "magnifyingglass")
                    }
                }
            }
        }
        .disabled(busy).fixedSize()
        .task { await update(nil, delete: false) }
        .alert(deleting ? "Delete this search?" : "Save this search on this Mac?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { item in
            Button(deleting ? "Delete" : "Save", role: deleting ? .destructive : nil) {
                let remove = deleting
                Task { await update(item, delete: remove) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text(deleting ? "This removes the saved query and filters. Bookmarks stay in the review." :
                 "The query text, including any quoted words, and filter settings stay on this Mac until you delete them. Search results are excluded.\n\n" + item.text)
        }
    }

    @MainActor private func update(_ item: SearchPreset?, delete: Bool) async {
        busy = true
        defer { busy = false }
        let store = store
        do {
            saved = try await Task.detached(priority: .utility) {
                guard let item else { return try store.load() }
                return try delete ? store.delete(item.id) : store.save(item)
            }.value
            if let item {
                selected = delete ? nil : item.id
                message = delete ? "Search deleted." : "Search saved on this Mac."
            }
        } catch {
            message = "Saved searches unavailable. " + error.localizedDescription
        }
    }
}
