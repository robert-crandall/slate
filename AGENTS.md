# Agent Instructions

## Architecture

- `Sources/NotesApp/`: Native macOS SwiftUI + AppKit shell (`swift build`, Swift 6, macOS 14+).
- `editor/`: TipTap 3 + vendored MIT `@lydie/markdown` WYSIWYG editor bundled locally into `Sources/NotesApp/Resources/EditorBundle/` via Vite (`bun run typecheck && bun run build`).
- `scripts/`: App icon generation (`generate-icon.swift`), `.app` bundle assembly (`build-app.sh`), and local `/Applications/Slate.app` refresh (`install-app.sh`).

## Editing & Markdown Rules

- Keep saved notes as plain Markdown; never inject YAML frontmatter on notes that do not already have it.
- Preserve untouched Markdown lines via `@lydie/markdown`'s splice-preserving serializer so Git diffs stay minimal.
- Keep this repository generic and public-safe: no hardcoded personal paths, personal scripts, or machine-specific URLs.

## Validation & Auto-Install

- Run `make test` to verify editor round-trip tests (`bun test ./src`), Swift build, and Swift unit tests (`swift test`).
- **Auto-install on every merged release:** Whenever you merge a PR into `main` on macOS, run `bun install --frozen-lockfile` in `editor/` on the updated `main` checkout. From the repository root, run `make test` and then `make install` if tests pass. This refreshes `/Applications/Slate.app` automatically (it builds and stages the release bundle, gracefully quits a running `Slate.app` after flushing pending saves, swaps `/Applications/Slate.app`, and relaunches if it was running).
