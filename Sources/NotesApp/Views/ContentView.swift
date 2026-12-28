import SwiftUI
import AppKit

struct TableMenuItems: View {
    let store: VaultStore
    let selection: TableSelection

    private func run(_ command: String) {
        guard store.activeTable == selection else { return }
        store.editorController.runTableCommand(command, selection: selection)
    }

    var body: some View {
        Button("Add Row Above") { run("addRowAbove") }
            .disabled(selection.includesHeader)
        Button("Add Row Below") { run("addRowBelow") }
        Button("Add Column Left") { run("addColumnLeft") }
        Button("Add Column Right") { run("addColumnRight") }
        Divider()
        Button("Align Left") { run("left") }
        Button("Align Center") { run("center") }
        Button("Align Right") { run("right") }
        Button("Clear Alignment") { run("none") }
        Divider()
        Button(selection.rows > 1 ? "Delete Rows" : "Delete Row") { run("deleteRow") }
        Button(selection.columns > 1 ? "Delete Columns" : "Delete Column") { run("deleteColumn") }
        Button("Delete Table", role: .destructive) { run("deleteTable") }
    }
}

struct ContentView: View {
    @Bindable var store: VaultStore
    @Environment(\.colorScheme) private var systemColorScheme

    @State private var showErrorDetails = false
    @State private var renameDraft: String = ""
    @State private var renameFolderDraft: String = ""
    @State private var newNoteDraft: String = ""
    @State private var newFolderDraft: String = ""

    private var effectiveScheme: ColorScheme {
        store.themeMode.preferredColorScheme ?? systemColorScheme
    }

    private var palette: Palette {
        Palette.resolve(style: store.themeStyle, scheme: effectiveScheme)
    }

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                if store.showSidebar {
                    let compactChrome = store.useThreePaneLayout && store.showInspector
                    SidebarView(store: store, palette: palette)
                        .frame(width: store.useThreePaneLayout ? (compactChrome ? 204 : 228) : 268)
                    Rectangle()
                        .fill(palette.hairline)
                        .frame(width: 1)

                    if store.useThreePaneLayout {
                        NoteListPaneView(store: store, palette: palette)
                            .frame(width: compactChrome ? 248 : 280)
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(width: 1)
                    }
                }

                workspacePane
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)

                if store.showInspector {
                    Rectangle()
                        .fill(palette.hairline)
                        .frame(width: 1)
                    InspectorView(store: store, palette: palette)
                        .frame(width: store.isThreePaneVisible ? 292 : 316)
                }
            }
            .background(palette.canvas)
            .onChange(of: store.newFolderParentPath) { _, parentPath in
                if parentPath != nil {
                    newFolderDraft = ""
                }
            }
            .alert(
                "New Folder",
                isPresented: Binding(
                    get: { store.newFolderParentPath != nil },
                    set: { isPresented in
                        if !isPresented {
                            store.newFolderParentPath = nil
                        }
                    }
                ),
                presenting: store.newFolderParentPath
            ) { parentFolderID in
                TextField("Folder name", text: $newFolderDraft)
                Button("Create") {
                    let name = newFolderDraft
                    store.createFolder(named: name, inside: parentFolderID)
                }
                Button("Cancel", role: .cancel) {}
            } message: { parentFolderID in
                Text("Create a subfolder inside \(parentFolderID)/.")
            }

            // Quick Switcher overlay (⌘K / ⇧⌘O)
            if store.showQuickSwitcher {
                Color.black.opacity(effectiveScheme == .dark ? 0.45 : 0.22)
                    .ignoresSafeArea()
                    .onTapGesture { store.showQuickSwitcher = false }

                VStack {
                    QuickSwitcherView(store: store, palette: palette)
                        .padding(.top, 56)
                    Spacer()
                }
                .transition(.opacity)
            }

            // Quiet floating Toast + 1-click Undo
            if let toast = store.toast {
                VStack {
                    Spacer()
                    toastView(toast)
                        .padding(.bottom, 22)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(store.themeMode.preferredColorScheme)
        .animation(.easeOut(duration: 0.14), value: store.showQuickSwitcher)
        .animation(.easeOut(duration: 0.14), value: store.showInspector)
        .animation(.easeOut(duration: 0.14), value: store.showSidebar)
        .animation(.easeOut(duration: 0.14), value: store.useThreePaneLayout)
        .animation(.easeOut(duration: 0.16), value: store.toast)
        .onChange(of: store.renameNoteTarget) { _, target in
            if let target {
                renameDraft = target.initialTitle
            }
        }
        .background(
            Color.clear.alert(
                "Rename Note",
                isPresented: Binding(
                    get: { store.renameNoteTarget != nil },
                    set: { isPresented in
                        if !isPresented {
                            store.renameNoteTarget = nil
                        }
                    }
                ),
                presenting: store.renameNoteTarget
            ) { target in
                TextField("Note title", text: $renameDraft)
                Button("Rename") {
                    let draft = renameDraft
                    store.renameNote(
                        atRelativePath: target.relativePath,
                        to: draft,
                        inVaultRoot: target.vaultURL
                    )
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Enter a new filename (without .md).")
            }
        )
        .onChange(of: store.renameFolderTarget) { _, target in
            if let target {
                renameFolderDraft = target.initialName
            }
        }
        .background(
            Color.clear.alert(
                "Rename Folder",
                isPresented: Binding(
                    get: { store.renameFolderTarget != nil },
                    set: { isPresented in
                        if !isPresented {
                            store.renameFolderTarget = nil
                        }
                    }
                ),
                presenting: store.renameFolderTarget
            ) { target in
                TextField("Folder name", text: $renameFolderDraft)
                Button("Rename") {
                    let draft = renameFolderDraft
                    store.renameFolder(
                        atRelativePath: target.folderPath,
                        to: draft,
                        inVaultRoot: target.vaultURL
                    )
                }
                Button("Cancel", role: .cancel) {}
            } message: { target in
                Text("Rename \"\(target.initialName)\".")
            }
        )
        .onChange(of: store.newNoteInFolderTarget) { _, target in
            if target != nil {
                newNoteDraft = ""
            }
        }
        .background(
            Color.clear.alert(
                "New Note",
                isPresented: Binding(
                    get: { store.newNoteInFolderTarget != nil },
                    set: { isPresented in
                        if !isPresented {
                            store.newNoteInFolderTarget = nil
                        }
                    }
                ),
                presenting: store.newNoteInFolderTarget
            ) { target in
                TextField("Note title", text: $newNoteDraft)
                Button("Create") {
                    let draft = newNoteDraft
                    store.createNote(
                        title: draft,
                        inExistingFolder: target.folderPath,
                        inVaultRoot: target.vaultURL
                    )
                }
                Button("Cancel", role: .cancel) {}
            } message: { target in
                Text("Create a note inside \(target.folderPath)/.")
            }
        )
    }

    // MARK: - Main Workspace

    private var workspacePane: some View {
        VStack(spacing: 0) {
            topHeaderBar
            Rectangle().fill(palette.hairline).frame(height: 1)

            if let error = store.errorBanner {
                errorBar(error)
                Rectangle().fill(palette.hairline).frame(height: 1)
            }

            if let notice = store.externalChangeNotice {
                externalChangeBar(notice)
                Rectangle().fill(palette.hairline).frame(height: 1)
            }

            if let note = store.selectedNote {
                editorArea(for: note)
            } else {
                emptyState
            }
        }
        .background(palette.canvas)
    }

    private var topHeaderBar: some View {
        ViewThatFits(in: .horizontal) {
            headerControls(compact: false)
            headerControls(compact: true)
        }
        .frame(height: 46)
    }

    private func headerControls(compact: Bool) -> some View {
        HStack(spacing: compact ? 3 : 10) {
            // Sidebar toggle (⌘0)
            Button {
                store.showSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(store.showSidebar ? palette.inkPrimary : palette.inkMuted)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help("Toggle Sidebar (⌘0)")

            // Optional 3-Pane View toggle (⌃⌘3)
            Button {
                store.toggleThreePaneLayout()
            } label: {
                Image(systemName: "rectangle.split.3x1")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(store.isThreePaneVisible ? palette.accent : palette.inkMuted)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .fill(store.isThreePaneVisible ? palette.accentSoft : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .help("Toggle 3-Pane View (⌃⌘3)")

            // Breadcrumbs
            if let note = store.selectedNote {
                if compact {
                    ViewThatFits(in: .horizontal) {
                        breadcrumbBar(for: note)
                        Text(note.displayTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.inkPrimary)
                            .lineLimit(1)
                            .help(note.relativePath)
                    }
                } else {
                    breadcrumbBar(for: note)
                        .frame(idealWidth: 100, alignment: .leading)
                }
            } else {
                Text("No note selected")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.inkMuted)
            }

            Spacer(minLength: compact ? 0 : 12)

            // WYSIWYG / Raw Markdown toggle (⌥⌘M)
            if store.selectedNote != nil {
                if let selection = store.activeTable {
                    Menu {
                        TableMenuItems(store: store, selection: selection)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "tablecells")
                            if !compact { Text("Table") }
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.accent)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(compact ? .hidden : .visible)
                    .padding(.horizontal, compact ? 0 : 8)
                    .frame(width: compact ? 30 : nil, height: 30)
                    .fixedSize()
                    .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: Radius.control))
                    .accessibilityLabel("Table")
                    .help("Edit table rows, columns, and alignment")
                }

                HStack(spacing: 2) {
                    ForEach(EditorSurfaceMode.allCases) { mode in
                        let isActive = store.editorSurfaceMode == mode
                        Button {
                            if store.editorSurfaceMode != mode {
                                store.toggleEditorSurfaceMode()
                            }
                        } label: {
                            Group {
                                if compact {
                                    Image(systemName: mode == .wysiwyg ? "textformat" : "chevron.left.forwardslash.chevron.right")
                                } else {
                                    Text(mode.rawValue)
                                }
                            }
                            .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                            .foregroundStyle(isActive ? palette.inkPrimary : palette.inkMuted)
                            .padding(.horizontal, compact ? 0 : 10)
                            .frame(width: compact ? 28 : nil, height: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(isActive ? palette.selectionBg : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(mode.rawValue)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .help(mode.rawValue)
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: Radius.control)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
                .help("Toggle WYSIWYG / Raw Markdown (⌥⌘M)")

                // Archive / Restore button (⌘⇧A)
                Button {
                    store.toggleArchiveForSelectedNote()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: store.selectedNote?.isArchived == true ? "arrow.uturn.backward" : "archivebox")
                            .font(.system(size: 12))
                        if !compact {
                            Text(store.selectedNote?.isArchived == true ? "Restore" : "Archive")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                    }
                    .foregroundStyle(palette.inkSecondary)
                    .padding(.horizontal, compact ? 0 : 10)
                    .frame(width: compact ? 30 : nil, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .strokeBorder(palette.hairline, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(store.selectedNote?.isArchived == true ? "Restore" : "Archive")
                .help(store.selectedNote?.isArchived == true ? "Restore from _archive/ (⌘⇧A)" : "Move to _archive/ (⌘⇧A)")

                // Delete / Move to Trash button (⌘⇧⌫)
                Button {
                    store.deleteSelectedNote()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.inkSecondary)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control)
                                .strokeBorder(palette.hairline, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Move to Trash (⌘⇧⌫)")

                // Right Inspector toggle (⌥⌘0)
                Button {
                    store.showInspector.toggle()
                    if store.showInspector && store.inspectorTab == .history {
                        store.refreshSelectedNoteHistory()
                    }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(store.showInspector ? palette.accent : palette.inkSecondary)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control)
                                .fill(store.showInspector ? palette.accentSoft : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .help("Toggle Inspector (⌥⌘0)")
            }

            // Settings (⌘,)
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.inkSecondary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, compact ? 8 : 14)
    }

    private func breadcrumbBar(for note: NoteItem) -> some View {
        let crumbs = note.folderBreadcrumbs

        return HStack(spacing: 2) {
            if note.isArchived {
                BreadcrumbSegmentButton(
                    title: "Archive",
                    helpText: "Show Archive in sidebar",
                    isArchive: true,
                    palette: palette
                ) {
                    store.jumpToArchiveSection()
                }
                .padding(.trailing, 3)
            }

            ForEach(Array(crumbs.enumerated()), id: \.element.id) { idx, crumb in
                BreadcrumbSegmentButton(
                    title: crumb.name,
                    helpText: "Show \(crumb.id) in sidebar",
                    isArchive: false,
                    palette: palette
                ) {
                    store.jumpToFolder(crumb.id)
                }

                if idx < crumbs.count - 1 {
                    Text("/")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkMuted.opacity(0.6))
                }
            }

            if !crumbs.isEmpty {
                Text("/")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.inkMuted.opacity(0.6))
                    .padding(.trailing, 3)
            }

            Text(note.displayTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.inkPrimary)
                .lineLimit(1)
                .layoutPriority(1)

            if store.gitStatus.dirtyPaths.contains(note.relativePath) {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .padding(.leading, 3)
                    .help("Uncommitted changes")
            }
        }
    }

    @ViewBuilder
    private func editorArea(for note: NoteItem) -> some View {
        switch store.editorSurfaceMode {
        case .wysiwyg:
            WebEditorView(
                store: store,
                controller: store.editorController,
                themeStyle: store.themeStyle,
                colorScheme: effectiveScheme,
                zoom: store.editorZoom,
                noteID: note.id,
                loadGeneration: store.editorLoadGeneration,
                wikiLinks: store.wikiLinks,
                markdown: store.editorText,
                isReadOnly: false
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .source:
            let generation = store.editorLoadGeneration
            MarkdownEditorView(
                controller: store.editorController,
                text: Binding(
                    get: { store.editorText },
                    set: { text in
                        guard store.editorLoadGeneration == generation else { return }
                        store.updateEditorText(text)
                    }
                ),
                palette: palette,
                isEditable: true
            )
            .id(generation)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func externalChangeBar(_ notice: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.warning)
            Text(notice)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.inkPrimary)
            Spacer()
            Button("Dismiss") {
                store.externalChangeNotice = nil
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(palette.inkMuted)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 38)
        .background(palette.warningSoft)
    }

    private var emptyState: some View {
        VStack {
            HStack {
                Text("Select a note or press ⌘K to search the vault.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(palette.inkSecondary)
                Spacer()
                Button("+ New Note") {
                    store.createNote(title: "Untitled Note", folder: "inbox")
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: Radius.card)
                    .fill(palette.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.card)
                            .strokeBorder(palette.hairline, lineWidth: 1)
                    )
            )
            .padding(32)
            Spacer()
        }
    }

    // MARK: - Quiet Feedback (Toast + Collapsible Error Bar)

    private func toastView(_ toast: ToastMessage) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(palette.success)

            Text(toast.text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.inkPrimary)

            if let undoLabel = toast.undoLabel, let undoAction = toast.undoAction {
                Button(undoLabel) {
                    store.toast = nil
                    undoAction()
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.accent)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: Radius.card)
                .fill(palette.surfaceRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        )
    }

    private func errorBar(_ error: ErrorBanner) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.danger)
                Text(error.summary)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)

                Spacer()

                Button(showErrorDetails ? "Details ▴" : "Details ▾") {
                    showErrorDetails.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.inkSecondary)

                if let retry = error.retryAction {
                    Button("Retry") {
                        store.errorBanner = nil
                        retry()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accent)
                }

                Button {
                    store.errorBanner = nil
                    showErrorDetails = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.inkMuted)
                }
                .buttonStyle(.plain)
            }

            if showErrorDetails {
                Text(error.details)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.inkSecondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control)
                            .fill(palette.canvas)
                    )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.dangerSoft)
    }
}

private struct BreadcrumbSegmentButton: View {
    let title: String
    let helpText: String
    let isArchive: Bool
    let palette: Palette
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(isArchive ? .system(size: 12, weight: .medium) : .system(size: 12.5))
                .foregroundStyle(isArchive ? palette.warning : (isHovering ? palette.inkPrimary : palette.inkMuted))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, isArchive ? 6 : 4)
                .padding(.vertical, isArchive ? 2 : 3)
                .background(
                    RoundedRectangle(cornerRadius: isArchive ? 4 : Radius.chip)
                        .fill(
                            isArchive
                                ? (isHovering ? palette.warning.opacity(0.22) : palette.warningSoft)
                                : (isHovering ? palette.accentSoft : Color.clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
        }
        .help(helpText)
        .accessibilityHint(helpText)
    }
}
