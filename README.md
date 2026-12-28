# Slate

A fast, native macOS SwiftUI + AppKit Markdown notes app for a Git-backed plain-Markdown vault.

## Architecture

- **Native macOS shell (SwiftUI + AppKit):** Collapsible Outline-style folder sidebar (`⌘0`) with optional 3-pane folder/note view (`⌃⌘3`), instant full-text + filename Quick Switcher (`⌘K` / `⇧⌘O`), first-class `_archive/` moves (`⌘⇧A`), Move to Trash (`⌘⇧⌫`), folder archive/restore and Move Folder to Trash (preserving nested subfolders and attachments) and in-place rename (`⌘⇧R`) with 1-click Undo, live FSEvents disk watcher, persisted theme/layout preferences, and a Brisk-inspired right Inspector (`⌥⌘0`) with clickable heading outline, backlinks, file stats, and per-note Git history/diffs (`⌘⇧H`).
- **WYSIWYG + `/` editor (`WKWebView` + TipTap 3 + vendored MIT `@lydie/markdown`):** Bundled locally via Vite into app resources (zero network calls at runtime). Uses `@lydie/markdown`'s splice-preserving serializer so untouched Markdown lines stay byte-for-byte identical in Git diffs and no YAML frontmatter is ever injected. Includes `/` slash commands, in-editor Find (`⌘F`), code-block language headers with 1-click Copy, interactive checklists, Markdown callout alerts, tables, clickable `[[wikilinks]]`, and raw Markdown toggle (`⌥⌘M`).
- **Themes:** Shared semantic tokens synced across SwiftUI and the editor (Quiet Studio Light / Ocean Dark, Structured Workbench, and Soft Wells).

## Printing and saving as PDF

Choose **File > Print…** (`⌘P`) to print the whole note, or choose **PDF > Save as PDF** in the macOS print dialog. Both the rich editor and raw Markdown view print the rendered note, including unsaved edits. The printout uses light colors and omits properties, search highlights, and editor controls. Printing also works for read-only notes.

## Wikilinks and slash commands

Type `[[` or `/` in the rich editor. Use ↑/↓ to move, Return to choose, or Escape to dismiss. VoiceOver announces the highlighted note or command, or “No results.” If visible notes share a name, the announcement includes the folder.

## Finding and replacing text

In the rich editor, press `⌘F` to find text. Return moves to the next match, Shift-Return moves back, and Escape closes Find. Searches ignore case and surrounding spaces. A phrase like `quick fox` matches `**quick** fox`, even across formatting and link labels. Matches stop at block boundaries, hard breaks, images, embeds, and wiki links.

Expand **Replace** or choose **Note > Find and Replace…** (`⌥⌘F`). Return in the replacement field replaces the current match and advances, wrapping at the end. Replacement text is literal and keeps the first matched character's formatting and link. Leave it blank to delete matches. **Replace All** changes the original matches once and undoes in one step. Read-only notes support Find only.

## Code blocks

When you turn a paragraph into a code block, Slate keeps links as Markdown text. For example, `See [site](Guide.md)` keeps both the label and the destination. Use Undo to restore the paragraph with its clickable link.

Click the language above a code block (including **Plain text**) or press `⌘L` inside it. Search by name or alias, then click a result or use ↑/↓ and Return. Escape cancels. Each language change undoes separately. **Plain text** clears the tag, or uses `text` when the fence has metadata so the metadata stays intact. **Copy** copies only the code, even in read-only notes.

Copying a whole block in the rich editor keeps its language, spacing, and metadata. Table cells save only inline content, so they don't offer a language picker.

Slate highlights code locally in the rich editor. Tags are case-insensitive, including aliases like `sh`, `js`, `ts`, `yml`, and `py`. Slate doesn't guess or rewrite existing tags. Untagged, unknown, and very large blocks stay plain.

Supported languages: Bash/Shell, C, C++, C#, CSS, Diff, Dockerfile, Go, HTML, Java, JavaScript, JSON, JSX, Kotlin, Markdown, PHP, Python, Ruby, Rust, SQL, Swift, Terraform/HCL, TOML, TypeScript, TSX, and YAML.

## Note properties

Open **Properties** above the rich editor to see a note's YAML frontmatter. The count includes each top-level entry. Slate separates simple list items with commas, keeps the layout of nested YAML, and shows invalid YAML as plain text. Properties starts collapsed and remembers your choice across notes and editor modes until you quit.

Choose **Edit in Markdown** to change the YAML. Find and Replace in the rich editor only affects the body. Slate preserves the original frontmatter when you edit the body and never adds it to a note without it.

## Saving rich text

If you add a bullet and turn it into a task before autosave, Slate keeps the surrounding items' original Markdown when it can match them in order. If duplicate items make the match ambiguous, Slate can reformat the list rather than guess which lines to reuse.

If Slate can't confirm that formatting will survive reopening, it still saves your text and warns at most once per note while the vault is open. For example, an inline formula starting with a dollar sign reopens as plain text. Existing TeX escapes stay intact.

## Pasting Markdown

Paste Markdown into the rich editor to insert headings, lists, tasks, tables, `[[wikilinks]]`, and `![[image.png|300]]` previews. Slate prefers formatted HTML with headings, lists, tables, or links, but reads Markdown from syntax-colored text. Pasted frontmatter stays in the note body.

Code blocks keep pasted text literal. Inline code keeps a single line of plain text literal. Pressing Enter ends inline code. If VS Code identifies a source language like Python, Slate keeps the code block. In Markdown and plain text modes, Slate formats recognized Markdown. Plain prose keeps normal paste behavior. Table cells accept inline Markdown such as `[[wikilinks]]`, not nested lists. A normal URL paste over selected text links that text. Undo removes a Markdown paste in one step.

## Editing tables

Markdown tables can't store nested lists. If you turn a cell into a list, Slate saves the contents on one line and keeps Markdown links clickable when you reopen the note.

Use **Format > Insert Table** or type `/table` to start a table. In the rich editor, place the cursor in a cell or drag across cells. Open **Table** beside the editor mode switch or choose **Format > Table**. Add a row or column on either side of the selection, delete the selected rows or columns, or align entire columns left, center, or right. **Clear Alignment** restores the Markdown default.

The first row is always the header. You can only add rows below it. Deleting the header promotes the next row. Deleting all rows or columns removes the table, as does **Delete Table**. Tab moves forward and adds a row at the end. Shift-Tab moves back. Undo reverses one table edit at a time.

## Linking notes

Type `[site](example.com)` to create a link when you type the closing `)`. Slate adds `https://` to bare domains. Or select text and choose **Format > Link…** (`⇧⌘K`), or type `/link`. Use the same shortcut with the cursor in a link to edit it or **Remove** the link but keep the text. For labels with inline code or mixed formatting, you can change or remove the URL but not rename the label. **Escape** cancels.

If the label is a web or email address, **Remove** keeps it as plain text when you reopen the note. Slate saves a Markdown character reference without changing the visible address. Quick Switcher and note previews decode character references in addresses. To link it again, select the text and choose **Format > Link…**, or delete and retype the address.

Type `[[` in the editor to search active notes by name or path. Click a suggestion, or use ↑/↓ and Enter or Tab. Escape dismisses suggestions without deleting what you typed. Finish typing `[[My Note]]`, `[[Note|alias]]`, or `[[Note#Heading]]` even if the note doesn't exist yet.

Slate inserts the note name when possible. For duplicate names, it includes just enough folders to distinguish the note. An exact vault-relative path wins over a longer path with the same ending. Backlinks use the same rule.

When you rename, move, archive, or restore a note or folder, Slate updates links to and from it that would break or point somewhere else. This includes wiki links, note and image embeds, Markdown links and images, and reference definitions for notes, PDFs, and other files in the vault. Moving a note leaves its attachments in place. Moving a folder takes its contents with it.

Slate keeps labels, titles, headings, aliases, and links that still work. It leaves missing or ambiguous targets, web URLs, code, frontmatter, and raw HTML alone. The move notification reports skipped updates. **Undo** restores the original link spelling in unchanged notes unless a name conflict requires a different path. In notes you edited afterward, it updates only links that would break or change targets on the way back.

When Slate changes links in the open note, it keeps your edits and cursor but clears the editor's undo history. Use **Undo** in the move notification to reverse the move and its link updates.

Markdown links like `[Other](Folder/Other%20Note.md)` use the current note's folder. Start the path with `/` for the vault root. Slate opens only the exact indexed path. Missing notes and paths outside the vault show “Note not found.” Web links and other files still open through macOS.

Use `[[Roadmap#Next Steps|Plan]]` or `[Plan](Roadmap.md#next-steps)` to jump to a heading. Both accept heading text or a GitHub-style slug. If they match different headings, Markdown links prefer the slug and wiki links prefer the text. Use `[[#Next Steps]]` or `[Plan](#Next%20Steps)` within the current note. If the heading is missing, Slate shows the top of the note.

Heading links and the Inspector use the visible text of defined reference links. Adding or removing a definition updates earlier headings without reopening the note. For example, once you add `[guide]: https://example.org`, `[Go](#setup)` jumps to the first `## [_Setup_][guide]` and `[Next](#setup-1)` jumps to the second.

## Image embeds

Paste a screenshot into the rich editor to save a timestamped PNG. If the clipboard also contains text, Slate pastes the text instead. Drop PNG, JPEG, GIF, WebP, or SVG files to insert them at the pointer in order. Slate links files already in the vault and copies other files, adding a number if a name is taken. Undo removes the links together and keeps the files.

Slate writes standard Markdown such as `![](../Media/My%20photo.png)`. New images go beside the note unless `.obsidian/app.json` sets `attachmentFolderPath`: `/` means the vault root, `./` the note's folder, `./images` a subfolder beside the note, and `images` a folder at the vault root. Slate never edits this setting.

Slate skips unsupported files and checks all the images before copying any of them. If an image is unreadable or empty, you can fix it and retry without leaving extra copies. If a write fails later, Slate keeps files it already saved. In either case, Slate shows an error and leaves the note unchanged.

Slate previews existing `![[photo.png]]` embeds on their own line or inside a paragraph. Use `![[photo.png|300]]` for a width in pixels or `![[photo.png|300x200]]` for width and height. Editing nearby text keeps the original embed syntax.

Cut or copy an embed to paste its Markdown in the same note, another note, or a plain text editor. Slate keeps the target, heading or block reference, and alias or size without copying or renaming the file. In list items and table cells, Slate inserts the embed inline. Undo reverses each cut and paste separately.

Slate looks in the note's folder, then at the vault root. A filename without a folder also works if it matches just one image elsewhere in the vault. Previews only load local PNG, JPEG, GIF, WebP, and SVG files. Missing, ambiguous, broken, or unsupported embeds stay as text chips.

## Changes outside Slate

Slate watches the vault for added, changed, and deleted Markdown files. It reloads clean notes automatically and reads each note from disk when you open it. Selecting the active note again keeps its undo history.

If another app changes, deletes, or replaces a note with a symlink while you're editing, Slate leaves that change in place and saves your edits in a separate `(Slate conflict).md` note. It saves the copy beside the original so relative links still work, or at the vault root if the folder is missing, unwritable, or replaced by a file or symlink. The notice shows the copy's path relative to the vault. Keep editing that copy or compare it with the original.

If another app changes the conflict copy too, Slate keeps both external versions. Pending edits from the same editor session go to the newest copy.

Slate checks the note folder before staging edits, swapping files, or creating a conflict copy. If it detects a change, Slate keeps your draft and offers **Retry**. A folder can still move between the last check and the swap, or while Slate updates or restores a recovery copy.

If another write races the final file swap, Slate keeps the displaced file beside the original as `Slate recovery <id>.md`.

If the volume doesn't support atomic file swaps, Slate leaves the original alone and saves your edits in a conflict copy. Further edits in that session update the same file, even if you rename it or move it within the vault. During that update, Slate temporarily moves the previous copy to a `Slate recovery <id>.bak` file. If the update fails, Slate restores the backup without overwriting another file or shows you where it kept the backup. If you switch vaults or quit, Slate shows any undismissed recovery locations first.

## Development

```bash
# Install editor dependencies on setup and whenever editor/bun.lock changes
cd editor && bun install --frozen-lockfile && cd ..

# Build editor bundle + Swift app and launch
make run

# Build standalone macOS app bundle (build/Slate.app) or refresh /Applications/Slate.app
make app
make install
make reinstall  # Install and launch /Applications/Slate.app

# Build the editor and run editor, Swift, and WebKit tests
make test
```

## License

MIT. Includes vendored MIT-licensed `@lydie/markdown` from [lydiehq/lydie](https://github.com/lydiehq/lydie) (see `editor/vendor/lydie-markdown/UPSTREAM.md`).
