import SwiftUI

@MainActor struct ShowPickListsView: View {
    @State private var store: ShowPickListStore
    private let provider: (any ShowPickInventoryProviding)?
    @State private var showingBuilder = false
    @State private var createdID: UUID?
    @State private var selectedID: UUID?
    @State private var deleteTarget: ShowPickListSummary?
    @State private var confirmingDelete = false
    @State private var failure: String?

    init() {
#if DEBUG
        if let fixture = ShowPickListFixture.makeDependencies() {
            _store = State(initialValue: fixture.store)
            provider = fixture.provider
            return
        }
#endif
        _store = State(initialValue: .shared)
        provider = nil
    }

    var body: some View {
        Group {
            if !store.isLoaded {
                ContentUnavailableView {
                    Label("Saved pick lists unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(store.error ?? "Your pick lists could not be opened.")
                } actions: {
                    Button("Retry") { store.reload() }
                }
            } else if store.lists.isEmpty {
                ContentUnavailableView {
                    Label("No pick lists yet", systemImage: "checklist")
                } description: {
                    Text("Choose the cards to bring and the show location to move them to.")
                } actions: {
                    newListButton.buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    listSection("In Progress", lists: store.lists.filter { $0.hasStarted && !$0.isFinished })
                    listSection("Ready to Pick", lists: store.lists.filter { !$0.hasStarted && !$0.isFinished })
                    listSection("Finished", lists: store.lists.filter(\.isFinished))
                }
            }
        }
        .navigationTitle("Pick Lists")
        .quickFeedback(.inventory, screen: "Pick Lists")
        .toolbar {
            if store.isLoaded && !store.lists.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { newListButton }
            }
        }
        .sheet(isPresented: $showingBuilder, onDismiss: {
            if let id = createdID {
                createdID = nil
                selectedID = id
            }
        }) {
            NavigationStack {
                ShowPickListBuilderView(store: store, provider: provider) { list in
                    createdID = list.id
                    showingBuilder = false
                }
            }
        }
        .navigationDestination(item: $selectedID) { id in
            ShowPickListDetailView(listID: id, store: store, provider: provider)
        }
        .confirmationDialog("Delete this pick list?", isPresented: $confirmingDelete,
                            titleVisibility: .visible, presenting: deleteTarget) { list in
            Button("Delete Pick List", role: .destructive) {
                do { try store.delete(listID: list.id) }
                catch { failure = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { list in
            Text("Delete “\(list.name)” and its saved picking progress from this iPhone?")
        }
        .failureAlert($failure)
    }

    private var newListButton: some View {
        Button {
            showingBuilder = true
        } label: { Label("New Pick List", systemImage: "plus") }
            .accessibilityIdentifier("pickLists.new")
    }

    @ViewBuilder private func listSection(_ title: String, lists: [ShowPickListSummary]) -> some View {
        if !lists.isEmpty {
            Section(title) {
                ForEach(lists) { list in
                    Button { selectedID = list.id } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(list.name).font(.headline)
                                if let destination = list.destination {
                                    Label(destination.name, systemImage: "mappin.and.ellipse")
                                        .font(.subheadline)
                                }
                                Text(list.createdAt, format: .dateTime.month().day().year())
                                    .font(.caption).foregroundStyle(.secondary)
                                if list.skippedQuantity > 0 {
                                    Text("\(list.skippedQuantity.formatted()) skipped").font(.caption)
                                }
                                if list.missingQuantity > 0 {
                                    Text("\(list.missingQuantity.formatted()) not in location").font(.caption)
                                }
                            }
                            Spacer()
                            Text("\(list.pickedQuantity.formatted()) / \(list.plannedQuantity.formatted())")
                                .monospacedDigit().font(.subheadline)
                                .accessibilityLabel("\(list.pickedQuantity) of \(list.plannedQuantity) copies picked")
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("pickLists.open." + list.id.uuidString)
                        .swipeActions(allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deleteTarget = list
                                confirmingDelete = true
                            } label: { Label("Delete", systemImage: "trash") }
                        }
                }
            }
        }
    }
}
