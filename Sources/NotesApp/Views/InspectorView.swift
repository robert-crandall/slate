import SwiftUI

/// Brisk-inspired right Inspector (`⌥⌘0`):
/// Tab 1: Outline & File Info (clickable headings, path, size, dates, word/line count).
/// Tab 2: Git History (uncommitted diff + `git log -p --follow`).
struct InspectorView: View {
    @Bindable var store: VaultStore
    let palette: Palette

    @State private var expandedCommitIDs: Set<String> = ["working-tree"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(palette.hairline).frame(height: 1)

            switch store.inspectorTab {
            case .info:
                infoAndOutlineTab
            case .history:
                historyTab
            }
        }
        .background(palette.sidebar)
        .onChange(of: store.inspectorTab) { _, newTab in
            if newTab == .history {
                store.refreshSelectedNoteHistory()
            }
        }
        .onChange(of: store.noteHistory) { _, commits in
            if let first = commits.first {
                expandedCommitIDs.insert(first.id)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            ForEach(InspectorTab.allCases) { tab in
                let isActive = store.inspectorTab == tab
                Button {
                    store.inspectorTab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? palette.inkPrimary : palette.inkSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control)
                                .fill(isActive ? palette.selectionBg : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }

            Spacer()

            Button {
                store.showInspector = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.inkMuted)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("Close Inspector (⌥⌘0)")
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
    }

    // MARK: - Tab 1: Outline & File Info

    private var infoAndOutlineTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let note = store.selectedNote {
                    // Heading Outline
                    VStack(alignment: .leading, spacing: 6) {
                        Text("OUTLINE")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(palette.inkMuted)

                        if store.headings.isEmpty {
                            Text("No headings in this note.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(palette.inkMuted)
                                .padding(.vertical, 4)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(store.headings) { heading in
                                    Button {
                                        store.editorController.scrollToHeading(heading.index)
                                    } label: {
                                        HStack(spacing: 6) {
                                            Text(heading.text)
                                                .font(.system(size: 13, weight: heading.level == 1 ? .semibold : .regular))
                                                .foregroundStyle(palette.inkPrimary)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.leading, CGFloat(max(0, heading.level - 1) * 12))
                                        .padding(.horizontal, 8)
                                        .frame(minHeight: 32)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    Rectangle().fill(palette.hairline).frame(height: 1)

                    // Backlinks
                    let backlinks = store.backlinksForSelectedNote
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("BACKLINKS")
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(palette.inkMuted)
                            Spacer()
                            if !backlinks.isEmpty {
                                Text("\(backlinks.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.inkMuted)
                            }
                        }

                        if backlinks.isEmpty {
                            Text("No notes link here yet.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(palette.inkMuted)
                                .padding(.vertical, 2)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(backlinks) { linkNote in
                                    Button {
                                        store.selectNote(linkNote)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(linkNote.displayTitle)
                                                .font(.system(size: 12.5, weight: .medium))
                                                .foregroundStyle(palette.accent)
                                                .lineLimit(1)
                                            if !linkNote.folderPath.isEmpty {
                                                Text(linkNote.folderPath)
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(palette.inkMuted)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 5)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    Rectangle().fill(palette.hairline).frame(height: 1)

                    // Brisk-style File Info
                    VStack(alignment: .leading, spacing: 10) {
                        Text("FILE INFO")
                            .font(.system(size: 11, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(palette.inkMuted)

                        infoRow("Path", value: note.relativePath, mono: true)
                        infoRow("Words", value: "\(store.liveWordCount)")
                        infoRow("Lines", value: "\(store.liveLineCount)")
                        infoRow("Size", value: ByteCountFormatter.string(fromByteCount: note.byteSize, countStyle: .file))
                        infoRow("Modified", value: note.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                        infoRow("Vault", value: store.vaultName)
                    }
                } else {
                    Text("No note selected.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.inkMuted)
                }
            }
            .padding(14)
        }
    }

    private func infoRow(_ label: String, value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.inkMuted)
            Text(value)
                .font(mono ? .system(size: 11.5, design: .monospaced) : .system(size: 12.5))
                .foregroundStyle(palette.inkPrimary)
                .textSelection(.enabled)
        }
    }

    // MARK: - Tab 2: Git History & Diff

    private var historyTab: some View {
        Group {
            if store.isLoadingHistory {
                VStack(spacing: 10) {
                    ProgressView().scaleEffect(0.8)
                    Text("Loading git log…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.inkMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.noteHistory.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No git history for this note.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.inkSecondary)
                    Text("Untracked notes will appear here after your first sync.")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.inkMuted)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(store.noteHistory) { commit in
                            commitCard(commit)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func commitCard(_ commit: GitCommitDiff) -> some View {
        let isExpanded = expandedCommitIDs.contains(commit.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded {
                    expandedCommitIDs.remove(commit.id)
                } else {
                    expandedCommitIDs.insert(commit.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(commit.shortHash)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(commit.isWorkingTree ? palette.warning : palette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(commit.isWorkingTree ? palette.warningSoft : palette.accentSoft)
                            )

                        Text(commit.relativeDate)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.inkMuted)

                        Spacer()

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.inkMuted)
                    }

                    Text(commit.message)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.inkPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .padding(10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                Rectangle().fill(palette.hairline).frame(height: 1)
                diffView(commit.diffText)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Radius.card)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card)
                        .strokeBorder(palette.hairline, lineWidth: 1)
                )
        )
    }

    private func diffView(_ rawDiff: String) -> some View {
        let lines = rawDiff.components(separatedBy: .newlines).filter { line in
            !line.hasPrefix("diff --git") &&
            !line.hasPrefix("index ") &&
            !line.hasPrefix("--- ") &&
            !line.hasPrefix("+++ ")
        }
        return ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    let isAdd = line.hasPrefix("+")
                    let isDel = line.hasPrefix("-")
                    let isHunk = line.hasPrefix("@@")

                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(
                            isAdd ? palette.diffAddInk :
                            isDel ? palette.diffDelInk :
                            isHunk ? palette.accent :
                            palette.inkSecondary
                        )
                        .padding(.horizontal, 8)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isAdd ? palette.diffAddBg :
                            isDel ? palette.diffDelBg :
                            Color.clear
                        )
                }
            }
            .padding(.vertical, 6)
        }
        .frame(maxHeight: 280)
    }
}
