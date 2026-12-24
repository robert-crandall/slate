import SwiftUI

struct QuickSwitcherView: View {
    @Bindable var store: VaultStore
    let palette: Palette

    @State private var query: String = ""
    @State private var includeArchived: Bool = false
    @State private var selectedIndex: Int = 0
    @FocusState private var isSearchFocused: Bool

    private var results: [SearchResult] {
        store.search(query: query, includeArchived: includeArchived)
    }

    var body: some View {
        ZStack {
            // Subtle backdrop scrim
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    store.showQuickSwitcher = false
                }

            VStack(spacing: 0) {
                // Search header with non-capsule input & archive toggle
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(palette.inkMuted)

                    TextField("Search notes by title, folder, or full text…", text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundStyle(palette.inkPrimary)
                        .focused($isSearchFocused)
                        .onSubmit {
                            openSelectedOrCreate()
                        }

                    if !query.isEmpty {
                        Button {
                            query = ""
                            selectedIndex = 0
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(palette.inkMuted)
                        }
                        .buttonStyle(.plain)
                    }

                    // Include Archive toggle
                    Button {
                        includeArchived.toggle()
                        selectedIndex = 0
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: includeArchived ? "archivebox.fill" : "archivebox")
                                .font(.system(size: 12))
                            Text("Archive")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(includeArchived ? palette.accent : palette.inkSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(
                            includeArchived ? palette.accentSoft : palette.surfaceRaised,
                            in: RoundedRectangle(cornerRadius: Radius.chip)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.chip)
                                .strokeBorder(includeArchived ? palette.accent.opacity(0.4) : palette.hairline, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Toggle _archive/ notes in search results")
                }
                .padding(.horizontal, 14)
                .frame(height: 48)
                .background(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.control)
                        .strokeBorder(isSearchFocused ? palette.accent : Color.clear, lineWidth: 2)
                        .padding(4)
                )

                Rectangle().fill(palette.hairline).frame(height: 1)

                // Results list
                if results.isEmpty {
                    HStack {
                        Text(includeArchived ? "No matching notes." : "No active notes match \"\(query)\".")
                            .font(.system(size: 13.5))
                            .foregroundStyle(palette.inkSecondary)
                        Spacer()
                        if !includeArchived && !store.archivedNotes.isEmpty {
                            Button("Search Archive") {
                                includeArchived = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.accent)
                        }
                        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                            Button("+ Create in inbox/") {
                                let title = query.trimmingCharacters(in: .whitespacesAndNewlines)
                                store.showQuickSwitcher = false
                                store.createNote(title: title, folder: "inbox")
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(palette.accent)
                            .padding(.leading, 8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                    .background(palette.surface)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { idx, result in
                                    resultRow(result, isSelected: idx == selectedIndex)
                                        .id(idx)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            openResult(result)
                                        }
                                }

                                // Quick create row when query has no exact title match
                                let title = query.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !title.isEmpty && !results.contains(where: {
                                    $0.note.displayTitle.caseInsensitiveCompare(title) == .orderedSame ||
                                    $0.note.title.caseInsensitiveCompare(title) == .orderedSame
                                }) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "plus.square")
                                            .font(.system(size: 14))
                                            .foregroundStyle(palette.accent)
                                        Text("Create \"\(title)\" in inbox/")
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(palette.inkPrimary)
                                        Spacer()
                                        Text("Plain Markdown")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(palette.inkMuted)
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 40)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        store.showQuickSwitcher = false
                                        store.createNote(title: title, folder: "inbox")
                                    }
                                }
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)
                        }
                        .frame(maxHeight: 400)
                        .onChange(of: selectedIndex) { _, newValue in
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                }

                Rectangle().fill(palette.hairline).frame(height: 1)

                // Footer keyboard hints
                HStack(spacing: 16) {
                    Text("\(results.count) \(results.count == 1 ? "result" : "results")\(includeArchived ? " (including archive)" : "")")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.inkMuted)
                    Spacer()
                    hintLabel("↑↓", "navigate")
                    hintLabel("↵", "open")
                    hintLabel("esc", "close")
                }
                .padding(.horizontal, 14)
                .frame(height: 34)
                .background(palette.surfaceRaised.opacity(0.7))
            }
            .frame(width: 640)
            .background(palette.surface)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.card)
                    .strokeBorder(palette.hairline, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.24), radius: 28, y: 12)
            .padding(.top, 64)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            isSearchFocused = true
            selectedIndex = 0
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            if !results.isEmpty {
                selectedIndex = max(0, selectedIndex - 1)
            }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !results.isEmpty {
                selectedIndex = min(results.count - 1, selectedIndex + 1)
            }
            return .handled
        }
        .onKeyPress(.escape) {
            store.showQuickSwitcher = false
            return .handled
        }
    }

    private func resultRow(_ result: SearchResult, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: result.note.isArchived ? "archivebox" : "doc.text")
                    .font(.system(size: 13))
                    .foregroundStyle(result.note.isArchived ? palette.warning : palette.inkMuted)

                Text(result.note.displayTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.inkPrimary)
                    .lineLimit(1)

                if result.note.isArchived {
                    Text("Archived")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.warningSoft, in: RoundedRectangle(cornerRadius: 4))
                }

                Spacer()

                Text(result.note.displayFolder)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.inkMuted)
                    .lineLimit(1)
            }

            if !result.snippet.isEmpty {
                HStack(spacing: 6) {
                    if let lineNum = result.matchedLineNumber {
                        Text("L\(lineNum)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.inkMuted)
                    }
                    Text(highlightedSnippet(result.snippet, query: query))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.inkSecondary)
                        .lineLimit(1)
                }
                .padding(.leading, 21)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected ? palette.selectionBg : Color.clear,
            in: RoundedRectangle(cornerRadius: Radius.control)
        )
    }

    private func highlightedSnippet(_ snippet: String, query: String) -> AttributedString {
        var attr = AttributedString(snippet)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attr }

        let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        for term in terms where !term.isEmpty {
            var searchRange = attr.startIndex..<attr.endIndex
            while let range = attr[searchRange].range(of: term, options: .caseInsensitive) {
                attr[range].foregroundColor = palette.inkPrimary
                attr[range].font = .system(size: 12.5, weight: .semibold)
                attr[range].backgroundColor = palette.accentSoft
                searchRange = range.upperBound..<attr.endIndex
            }
        }
        return attr
    }

    private func hintLabel(_ key: String, _ desc: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.inkSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.hairline, lineWidth: 1))
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.inkMuted)
        }
    }

    private func openSelectedOrCreate() {
        if results.indices.contains(selectedIndex) {
            openResult(results[selectedIndex])
        } else {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                store.showQuickSwitcher = false
                store.createNote(title: trimmed, folder: "inbox")
            }
        }
    }

    private func openResult(_ result: SearchResult) {
        if result.note.isArchived {
            store.sidebarSection = .archive
        } else if store.sidebarSection == .archive {
            store.sidebarSection = .notes
        }
        store.selectNote(result.note)
        store.showQuickSwitcher = false
    }
}
