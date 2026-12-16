import SwiftUI

struct SidebarView: View {
    @Bindable var store: VaultStore
    let palette: Palette

    @State private var showingNewNotePopover = false
    @State private var newNoteTitle = ""
    @State private var activeDropTarget: NoteDropDestination?

    var body: some View {
        VStack(spacing: 0) {
            // Top vault mode switcher (Live Read-Only vs Sandbox Writable)
            vaultModeHeader
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 10)

            // Search trigger (non-capsule, 7px radius, >= 36px hit height)
            Button {
                store.showQuickSwitcher = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.inkMuted)
                    Text("Search notes…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(palette.inkMuted)
                    Spacer()
                    Text("⌘K")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.inkMuted)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.control)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            // Primary section switcher (Notes / Recent / Archive)
            VStack(spacing: 2) {
                sectionRow(
                    section: .notes,
                    icon: store.useThreePaneLayout ? "tray.full" : "folder",
                    title: store.useThreePaneLayout ? "All Notes" : "Vault",
                    count: store.activeNoteCount,
                    dropDestination: .notesSection
                )
                sectionRow(
                    section: .recent,
                    icon: "clock",
                    title: "Recent",
                    count: store.recentNotes.count,
                    dropDestination: nil
                )
                sectionRow(
                    section: .archive,
                    icon: "archivebox",
                    title: "Archive",
                    count: store.archivedNotes.count,
                    dropDestination: .archiveSection
                )
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)

            Rectangle().fill(palette.hairline).frame(height: 1)

            // Main scrollable list / tree
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if store.useThreePaneLayout {
                            if store.sidebarSection == .archive {
                                if !store.archivedRootFolders.isEmpty {
                                    Text("ARCHIVED FOLDERS")
                                        .font(.system(size: 11, weight: .semibold))
                                        .tracking(0.6)
                                        .foregroundStyle(palette.inkMuted)
                                        .padding(.horizontal, 12)
                                        .padding(.top, 6)
                                        .padding(.bottom, 4)

                                    ForEach(store.archivedRootFolders) { folder in
                                        FolderTreeRow(
                                            folder: folder,
                                            depth: 0,
                                            store: store,
                                            palette: palette
                                        )
                                    }
                                }
                            } else {
                                ForEach(store.rootFolders) { folder in
                                    FolderTreeRow(
                                        folder: folder,
                                        depth: 0,
                                        store: store,
                                        palette: palette
                                    )
                                }
                            }
                        } else {
                            switch store.sidebarSection {
                            case .notes:
                                ForEach(store.rootFolders) { folder in
                                    FolderTreeRow(
                                        folder: folder,
                                        depth: 0,
                                        store: store,
                                        palette: palette
                                    )
                                }
                                if !store.rootLooseNotes.isEmpty {
                                    rootSectionHeader(
                                        title: "VAULT ROOT",
                                        destination: .folder("")
                                    )

                                    ForEach(store.rootLooseNotes) { note in
                                        noteRow(note, depth: 0, showFolder: false)
                                    }
                                }

                            case .recent:
                                if store.recentNotes.isEmpty {
                                    emptyStrip("No recent notes.")
                                } else {
                                    ForEach(store.recentNotes) { note in
                                        noteRow(note, depth: 0, showFolder: true)
                                    }
                                }

                            case .archive:
                                if store.archivedNotes.isEmpty && store.archivedRootFolders.isEmpty {
                                    emptyStrip("Archive is empty.")
                                } else {
                                    ForEach(store.archivedRootFolders) { folder in
                                        FolderTreeRow(
                                            folder: folder,
                                            depth: 0,
                                            store: store,
                                            palette: palette
                                        )
                                    }
                                    if !store.archivedLooseNotes.isEmpty {
                                        if !store.archivedRootFolders.isEmpty {
                                            rootSectionHeader(
                                                title: "ARCHIVE ROOT",
                                                destination: .folder("_archive")
                                            )
                                        }

                                        ForEach(store.archivedLooseNotes) { note in
                                            archivedNoteRow(note)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    .padding(.horizontal, 8)
                }
                .task(id: store.sidebarScrollRequest?.id) {
                    guard let request = store.sidebarScrollRequest else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    // Always scroll to the top-level ForEach ID first so LazyVStack materializes off-screen root rows.
                    proxy.scrollTo(request.rootFolderID, anchor: .top)
                    try? await Task.sleep(for: .milliseconds(25))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        proxy.scrollTo("folder:\(request.folderID)", anchor: .center)
                    }
                    store.consumeSidebarScrollRequest(request.id)
                }
            }

            Rectangle().fill(palette.hairline).frame(height: 1)

            // Bottom Git status & sync footer
            gitFooter
        }
        .background(palette.sidebar)
    }

    private var vaultModeHeader: some View {
        HStack(spacing: 8) {
            Menu {
                Button {
                    store.openVaultFolderPanel()
                } label: {
                    Label("Open Vault Folder…", systemImage: "folder")
                }

                Divider()

                Button {
                    store.reloadVault()
                } label: {
                    Label("Reload Vault Index", systemImage: "arrow.clockwise")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.inkSecondary)
                    Text(store.vaultName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.inkMuted)
                }
                .padding(.horizontal, 9)
                .frame(height: 32)
                .background(palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.chip))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.chip)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .disabled(store.isSwitchingVault)

            Spacer()

            Button {
                newNoteTitle = ""
                showingNewNotePopover = true
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New note in inbox/ (⌘N)")
            .popover(isPresented: $showingNewNotePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("New note in inbox/")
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
                            let t = newNoteTitle
                            showingNewNotePopover = false
                            store.createNote(title: t, folder: "inbox")
                        }
                    HStack {
                        Text("Plain Markdown · no frontmatter")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                        Spacer()
                        Button("Create") {
                            let t = newNoteTitle
                            showingNewNotePopover = false
                            store.createNote(title: t, folder: "inbox")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .frame(width: 280)
            }
        }
    }

    @ViewBuilder
    private func sectionRow(
        section: SidebarSection,
        icon: String,
        title: String,
        count: Int,
        dropDestination: NoteDropDestination?
    ) -> some View {
        let active: Bool = {
            if store.useThreePaneLayout && (section == .notes || section == .archive) {
                return store.sidebarSection == section && store.selectedFolderPath == nil
            }
            return store.sidebarSection == section
        }()
        let targeted = dropDestination != nil && activeDropTarget == dropDestination
        let row = Button {
            store.sidebarSection = section
            store.selectedFolderPath = nil
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle((targeted || active) ? palette.accent : palette.inkMuted)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 13.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(palette.inkPrimary)
                Spacer()
                Text("\(count)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.inkMuted)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(
                targeted ? palette.accentSoft : (active ? palette.selectionBg : Color.clear),
                in: RoundedRectangle(cornerRadius: Radius.control)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.control)
                    .strokeBorder(targeted ? palette.accent : Color.clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if let dropDestination {
            row
                .contentShape(Rectangle())
                .dropDestination(for: NoteDragItem.self) { items, _ in
                    store.handleNoteDrop(items, onto: dropDestination)
                } isTargeted: { hovering in
                    if hovering {
                        activeDropTarget = dropDestination
                    } else if activeDropTarget == dropDestination {
                        activeDropTarget = nil
                    }
                }
        } else {
            row
        }
    }

    private func rootSectionHeader(
        title: String,
        destination: NoteDropDestination
    ) -> some View {
        let targeted = activeDropTarget == destination
        return Text(title)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.6)
            .foregroundStyle(targeted ? palette.accent : palette.inkMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                targeted ? palette.accentSoft : Color.clear,
                in: RoundedRectangle(cornerRadius: Radius.chip)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.chip)
                    .strokeBorder(targeted ? palette.accent : Color.clear, lineWidth: 1.5)
            )
            .padding(.horizontal, 2)
            .padding(.top, 10)
            .contentShape(Rectangle())
            .dropDestination(for: NoteDragItem.self) { items, _ in
                store.handleNoteDrop(items, onto: destination)
            } isTargeted: { hovering in
                if hovering {
                    activeDropTarget = destination
                } else if activeDropTarget == destination {
                    activeDropTarget = nil
                }
            }
    }

    private func noteRow(_ note: NoteItem, depth: Int, showFolder: Bool) -> some View {
        let selected = store.selectedNoteID == note.id
        let isDirty = store.gitStatus.dirtyPaths.contains(note.relativePath)
        return HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 12.5))
                .foregroundStyle(selected ? palette.accent : palette.inkMuted)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 1) {
                Text(note.title)
                    .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                    .foregroundStyle(palette.inkPrimary)
                    .lineLimit(1)
                if showFolder {
                    Text(note.displayFolder)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.inkMuted)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isDirty {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help("Modified in Git")
            }
        }
        .padding(.leading, CGFloat(depth) * 14 + 10)
        .padding(.trailing, 10)
        .frame(minHeight: showFolder ? 44 : 36)
        .background(
            selected ? palette.selectionBg : Color.clear,
            in: RoundedRectangle(cornerRadius: Radius.control)
        )
        .selectableNoteRow {
            store.selectNote(note)
        }
        .draggable(store.makeDragItem(for: note)) {
            NoteDragPreview(title: note.title, isArchived: note.isArchived, palette: palette)
        }
        .contextMenu {
            Button {
                store.archiveNote(note)
            } label: {
                Label("Archive Note", systemImage: "archivebox")
            }
            Divider()
            Button(role: .destructive) {
                store.deleteNote(note)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        }
    }

    private func archivedNoteRow(_ note: NoteItem) -> some View {
        let selected = store.selectedNoteID == note.id
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "archivebox")
                    .font(.system(size: 12.5))
                    .foregroundStyle(selected ? palette.warning : palette.inkMuted)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(note.title)
                        .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(1)
                    Text(note.displayFolder)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.inkMuted)
                        .lineLimit(1)
                }
                Spacer()
            }
            .selectableNoteRow {
                store.selectNote(note)
            }

            Button {
                store.unarchiveNote(note)
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Restore from Archive")
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 44)
        .background(
            selected ? palette.selectionBg : Color.clear,
            in: RoundedRectangle(cornerRadius: Radius.control)
        )
        .contentShape(Rectangle())
        .draggable(store.makeDragItem(for: note)) {
            NoteDragPreview(title: note.title, isArchived: note.isArchived, palette: palette)
        }
        .contextMenu {
            Button {
                store.unarchiveNote(note)
            } label: {
                Label("Restore from Archive", systemImage: "arrow.uturn.backward")
            }
            Divider()
            Button(role: .destructive) {
                store.deleteNote(note)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        }
    }

    private func emptyStrip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(palette.inkMuted)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surfaceRaised.opacity(0.6), in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Radius.control).strokeBorder(palette.hairline, lineWidth: 1))
            .padding(.horizontal, 4)
            .padding(.top, 4)
    }

    private var gitFooter: some View {
        HStack(spacing: 8) {
            if store.gitStatus.isGitRepo {
                Circle()
                    .fill(store.gitStatus.isClean ? palette.success : palette.warning)
                    .frame(width: 7, height: 7)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(store.gitStatus.branch)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.inkPrimary)
                        Text(store.gitStatus.isClean ? "clean" : "\(store.gitStatus.totalDirtyCount) dirty")
                            .font(.system(size: 11.5))
                            .foregroundStyle(store.gitStatus.isClean ? palette.inkMuted : palette.warning)
                    }
                    if !store.gitStatus.lastCommitRelative.isEmpty {
                        Text("Last sync \(store.gitStatus.lastCommitRelative)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.inkMuted)
                            .lineLimit(1)
                    }
                }
            } else {
                Text("Not a Git repo")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkMuted)
            }

            Spacer()

            Button {
                store.triggerSync()
            } label: {
                HStack(spacing: 4) {
                    if store.isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 12))
                    }
                    Text("Sync")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(palette.inkPrimary)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.chip))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.chip)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(store.isSyncing)
            .help("Run Git sync (⌘⇧S)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

struct FolderActionsMenuContent: View {
    let folderID: String
    let isArchived: Bool
    @Bindable var store: VaultStore

    var body: some View {
        if isArchived {
            Button {
                store.unarchiveFolder(folderID)
            } label: {
                Label("Restore Folder", systemImage: "arrow.uturn.backward")
            }
        } else {
            if !folderID.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                Button {
                    store.promptNewFolder(inside: folderID)
                } label: {
                    Label("New Folder…", systemImage: "folder.badge.plus")
                }

                Divider()
            }

            Button {
                store.archiveFolder(folderID)
            } label: {
                Label("Archive Folder", systemImage: "archivebox")
            }
        }

        Divider()

        Button(role: .destructive) {
            store.deleteFolder(folderID)
        } label: {
            Label("Move Folder to Trash", systemImage: "trash")
        }
    }
}

private struct FolderTreeRow: View {
    let folder: FolderNode
    let depth: Int
    @Bindable var store: VaultStore
    let palette: Palette

    @State private var isHoveringHeader = false
    @State private var isDropTargeted = false

    private var isExpanded: Bool {
        store.expandedFolders.contains(folder.id)
    }

    private var isSelectedFolder: Bool {
        store.useThreePaneLayout &&
        store.sidebarSection == (folder.isArchived ? .archive : .notes) &&
        store.selectedFolderPath == folder.id
    }

    private func toggleExpanded() {
        if isExpanded {
            store.expandedFolders.remove(folder.id)
        } else {
            store.expandedFolders.insert(folder.id)
        }
    }

    private var trailingBadgeOrMenu: some View {
        let showMenuIcon = isHoveringHeader || isSelectedFolder
        return ZStack {
            Text("\(folder.totalNoteCount)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(palette.inkMuted)
                .frame(width: 36, height: 36)
                .opacity(showMenuIcon ? 0 : 1)
                .allowsHitTesting(false)

            // Keep Menu permanently mounted so moving the pointer into the popup never unmounts it.
            Menu {
                FolderActionsMenuContent(
                    folderID: folder.id,
                    isArchived: folder.isArchived,
                    store: store
                )
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isSelectedFolder ? palette.inkPrimary : palette.inkSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 36, height: 36)
            .opacity(showMenuIcon ? 1 : 0)
            .help("Folder actions for \(folder.name)")
            .accessibilityLabel("Folder actions for \(folder.name)")
        }
        .frame(width: 36, height: 36)
    }

    var body: some View {
        let leadingIndent = CGFloat(depth) * 14 + 8

        VStack(alignment: .leading, spacing: 2) {
            Group {
                if store.useThreePaneLayout {
                    HStack(spacing: 0) {
                        if folder.subfolders.isEmpty {
                            Color.clear
                                .frame(width: leadingIndent + 20, height: 36)
                        } else {
                            Button {
                                toggleExpanded()
                            } label: {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.inkMuted)
                                    .frame(width: 20, height: 36)
                                    .padding(.leading, leadingIndent)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isExpanded ? "Collapse \(folder.name)" : "Expand \(folder.name)")
                        }

                        Button {
                            store.sidebarSection = folder.isArchived ? .archive : .notes
                            store.selectedFolderPath = folder.id
                        } label: {
                            let showFilledFolder = isSelectedFolder || (!folder.subfolders.isEmpty && isExpanded)
                            HStack(spacing: 6) {
                                Image(systemName: showFilledFolder ? "folder.fill" : "folder")
                                    .font(.system(size: 13))
                                    .foregroundStyle(isSelectedFolder ? palette.accent : (folder.isArchived ? palette.warning : palette.inkSecondary))
                                    .frame(width: 16)

                                Text(folder.name)
                                    .font(.system(size: 13.5, weight: isSelectedFolder ? .semibold : .medium))
                                    .foregroundStyle(palette.inkPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)
                            }
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        trailingBadgeOrMenu
                    }
                    .background(
                        isDropTargeted ? palette.accentSoft : (isSelectedFolder ? palette.selectionBg : Color.clear),
                        in: RoundedRectangle(cornerRadius: Radius.control)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .strokeBorder(isDropTargeted ? palette.accent : Color.clear, lineWidth: 1.5)
                    )
                } else {
                    HStack(spacing: 0) {
                        Button {
                            toggleExpanded()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.inkMuted)
                                    .frame(width: 14)

                                Image(systemName: isExpanded ? "folder.fill" : "folder")
                                    .font(.system(size: 13))
                                    .foregroundStyle(isDropTargeted ? palette.accent : (folder.isArchived ? palette.warning : palette.inkSecondary))
                                    .frame(width: 16)

                                Text(folder.name)
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(palette.inkPrimary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)
                            }
                            .padding(.leading, leadingIndent)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        trailingBadgeOrMenu
                    }
                    .background(
                        isDropTargeted ? palette.accentSoft : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.control)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .strokeBorder(isDropTargeted ? palette.accent : Color.clear, lineWidth: 1.5)
                    )
                }
            }
            .id("folder:\(folder.id)")
            .contentShape(Rectangle())
            .onHover { hovering in
                isHoveringHeader = hovering
            }
            .dropDestination(for: NoteDragItem.self) { items, _ in
                store.handleNoteDrop(items, onto: .folder(folder.id))
            } isTargeted: { hovering in
                isDropTargeted = hovering
            }
            .contextMenu {
                FolderActionsMenuContent(
                    folderID: folder.id,
                    isArchived: folder.isArchived,
                    store: store
                )
            }

            if isExpanded {
                ForEach(folder.subfolders) { sub in
                    FolderTreeRow(folder: sub, depth: depth + 1, store: store, palette: palette)
                }

                if !store.useThreePaneLayout {
                    ForEach(folder.notes) { note in
                        let selected = store.selectedNoteID == note.id
                        let isDirty = store.gitStatus.dirtyPaths.contains(note.relativePath)
                        HStack(spacing: 8) {
                            Image(systemName: note.isArchived ? "archivebox" : "doc.text")
                                .font(.system(size: 12.5))
                                .foregroundStyle(selected ? (note.isArchived ? palette.warning : palette.accent) : palette.inkMuted)
                                .frame(width: 16)

                            Text(note.title)
                                .font(.system(size: 13.5, weight: selected ? .medium : .regular))
                                .foregroundStyle(palette.inkPrimary)
                                .lineLimit(1)

                            Spacer()

                            if isDirty {
                                Circle()
                                    .fill(palette.warning)
                                    .frame(width: 6, height: 6)
                            }
                        }
                        .padding(.leading, CGFloat(depth + 1) * 14 + 14)
                        .padding(.trailing, 10)
                        .frame(height: 36)
                        .background(
                            selected ? palette.selectionBg : Color.clear,
                            in: RoundedRectangle(cornerRadius: Radius.control)
                        )
                        .selectableNoteRow {
                            store.selectNote(note)
                        }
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
            }
        }
    }
}

struct NoteDragPreview: View {
    let title: String
    let isArchived: Bool
    let palette: Palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isArchived ? "archivebox" : "doc.text")
                .font(.system(size: 12))
                .foregroundStyle(isArchived ? palette.warning : palette.accent)
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control)
                .strokeBorder(palette.accent, lineWidth: 1.5)
        )
    }
}

extension View {
    /// Makes a draggable note row selectable via pointer click, keyboard navigation
    /// (Tab + Space/Return), and VoiceOver without a `Button` wrapper competing with `.draggable`.
    func selectableNoteRow(action: @escaping () -> Void) -> some View {
        self
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .focusable(interactions: .activate)
            .onKeyPress(.space) {
                action()
                return .handled
            }
            .onKeyPress(.return) {
                action()
                return .handled
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
    }
}
