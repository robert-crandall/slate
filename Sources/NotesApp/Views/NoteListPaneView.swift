import SwiftUI

struct NoteListPaneView: View {
    @Bindable var store: VaultStore
    let palette: Palette

    @State private var filterText: String = ""
    @State private var showFilterField: Bool = false
    @State private var showingNewNotePopover: Bool = false
    @State private var newNoteTitle: String = ""

    private var paneTitle: String {
        switch store.sidebarSection {
        case .notes:
            if let folder = store.selectedFolderPath {
                return (folder as NSString).lastPathComponent
            }
            return "All Notes"
        case .recent:
            return "Recent"
        case .archive:
            if let folder = store.selectedFolderPath, folder.hasPrefix("_archive/") {
                return (folder as NSString).lastPathComponent
            }
            return "Archive"
        }
    }

    private var targetFolderForNewNote: String {
        if store.sidebarSection == .notes, let folder = store.selectedFolderPath, !folder.isEmpty {
            return folder
        }
        return "inbox"
    }

    private var filteredNotes: [NoteItem] {
        let base = store.notesForMiddlePane
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        let query = trimmed.lowercased()
        return base.filter { note in
            note.title.lowercased().contains(query) ||
            note.previewSnippet.lowercased().contains(query)
        }
    }

    private struct DateGroup: Identifiable {
        let id: String
        let title: String
        let notes: [NoteItem]
    }

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMM")
        return f
    }()

    private static let monthYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return f
    }()

    private func groupedByMonth(from notes: [NoteItem]) -> [DateGroup] {
        let calendar = Calendar.current
        let currentYear = calendar.component(.year, from: Date())

        var order: [String] = []
        var buckets: [String: (title: String, notes: [NoteItem])] = [:]

        for note in notes {
            let comps = calendar.dateComponents([.year, .month], from: note.modifiedAt)
            let year = comps.year ?? currentYear
            let month = comps.month ?? 1
            let key = String(format: "%04d-%02d", year, month)
            if buckets[key] == nil {
                let title = (year == currentYear)
                    ? Self.monthFormatter.string(from: note.modifiedAt)
                    : Self.monthYearFormatter.string(from: note.modifiedAt)
                order.append(key)
                buckets[key] = (title: title, notes: [])
            }
            buckets[key]?.notes.append(note)
        }

        return order.compactMap { key in
            guard let entry = buckets[key] else { return nil }
            return DateGroup(id: key, title: entry.title, notes: entry.notes)
        }
    }

    private func shouldShowFolderSubtitle(for note: NoteItem) -> Bool {
        if store.sidebarSection == .recent { return true }
        guard let selectedFolder = store.selectedFolderPath else { return true }
        return note.folderPath != selectedFolder
    }

    var body: some View {
        let notes = filteredNotes

        VStack(spacing: 0) {
            paneHeader(count: notes.count)
            Rectangle().fill(palette.hairline).frame(height: 1)

            if showFilterField {
                filterBar
                Rectangle().fill(palette.hairline).frame(height: 1)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if notes.isEmpty {
                        Text(filterText.isEmpty ? "No notes in this view." : "No matching notes.")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.inkMuted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                    } else if store.noteListSortOrder == .titleAscending {
                        ForEach(notes) { note in
                            noteCard(note)
                        }
                    } else {
                        ForEach(groupedByMonth(from: notes)) { group in
                            Text(group.title)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.inkMuted)
                                .padding(.horizontal, 12)
                                .padding(.top, 12)
                                .padding(.bottom, 4)

                            ForEach(group.notes) { note in
                                noteCard(note)
                            }
                        }
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
            }
        }
        .background(palette.surface)
    }

    private func paneHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Text(paneTitle)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.inkPrimary)
                .lineLimit(1)

            Text("\(count)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.inkMuted)

            Spacer(minLength: 4)

            Button {
                showFilterField.toggle()
                if !showFilterField { filterText = "" }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5))
                    .foregroundStyle(showFilterField ? palette.accent : palette.inkSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(showFilterField ? palette.accentSoft : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .help("Filter notes in this folder")

            Menu {
                ForEach(NoteListSortOrder.allCases) { order in
                    Button {
                        store.noteListSortOrder = order
                    } label: {
                        Label(order.rawValue, systemImage: store.noteListSortOrder == order ? "checkmark" : "arrow.up.arrow.down")
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 26, height: 26)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Sort notes")

            Button {
                newNoteTitle = ""
                showingNewNotePopover = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New note in \(targetFolderForNewNote)/")
            .popover(isPresented: $showingNewNotePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("New note in \(targetFolderForNewNote)/")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)
                    TextField("Note title…", text: $newNoteTitle)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5))
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.control))
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.control)
                                .strokeBorder(palette.accent, lineWidth: 1.5)
                        )
                        .onSubmit {
                            let title = newNoteTitle
                            showingNewNotePopover = false
                            store.createNote(title: title, folder: targetFolderForNewNote)
                        }
                    HStack {
                        Text("Plain Markdown · no frontmatter")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                        Spacer()
                        Button("Create") {
                            let title = newNoteTitle
                            showingNewNotePopover = false
                            store.createNote(title: title, folder: targetFolderForNewNote)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(14)
                .frame(width: 280)
                .background(palette.surface)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
    }

    private var filterBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.inkMuted)
            TextField("Filter \(paneTitle)…", text: $filterText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.inkPrimary)
            if !filterText.isEmpty {
                Button {
                    filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(palette.surfaceRaised.opacity(0.6))
    }

    private func noteCard(_ note: NoteItem) -> some View {
        let selected = store.selectedNoteID == note.id
        let isDirty = store.gitStatus.dirtyPaths.contains(note.relativePath)
        let snippet = note.previewSnippet

        return Button {
            store.selectNote(note)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(note.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isDirty {
                        Circle()
                            .fill(palette.warning)
                            .frame(width: 6, height: 6)
                            .help("Modified in Git")
                    }
                }

                if !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 6) {
                    Text(note.modifiedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.inkMuted)

                    if shouldShowFolderSubtitle(for: note) {
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                        Text(note.displayFolder)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? palette.selectionBg : Color.clear,
                in: RoundedRectangle(cornerRadius: Radius.control)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .draggable(store.makeDragItem(for: note)) {
            NoteDragPreview(title: note.title, isArchived: note.isArchived, palette: palette)
        }
        .contextMenu {
            if note.isArchived {
                Button {
                    store.unarchiveNote(note)
                } label: {
                    Label("Restore from Archive", systemImage: "arrow.uturn.backward")
                }
            } else {
                Button {
                    store.archiveNote(note)
                } label: {
                    Label("Archive Note", systemImage: "archivebox")
                }
            }
            Divider()
            Button(role: .destructive) {
                store.deleteNote(note)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        }
    }
}
