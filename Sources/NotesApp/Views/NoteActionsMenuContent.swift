import SwiftUI

struct NoteActionsMenuContent: View {
    let note: NoteItem
    @Bindable var store: VaultStore

    var body: some View {
        Button {
            store.promptRenameNote(note)
        } label: {
            Label("Rename…", systemImage: "pencil")
        }

        Button {
            store.duplicateNote(note)
        } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }

        Divider()

        Button {
            store.revealNote(note)
        } label: {
            Label("Reveal in Finder", systemImage: "folder")
        }

        Button {
            store.copyRelativePath(for: note)
        } label: {
            Label("Copy Relative Path", systemImage: "doc.on.doc")
        }

        Divider()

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
