.PHONY: build-editor test-editor build run run-live app install reinstall test clean

build-editor:
	cd editor && bun run typecheck && bun run build

test-editor:
	cd editor && bun test ./src

build: build-editor
	swift build

run: build
	swift run NotesApp

VAULT ?= $(HOME)/Notes

run-live: build
	swift run NotesApp --vault "$(VAULT)"

app:
	bash scripts/build-app.sh

install:
	bash scripts/install-app.sh

reinstall:
	bash scripts/install-app.sh --relaunch

test: build-editor test-editor
	swift build
	swift test

clean:
	rm -rf .build build Sources/NotesApp/Resources/EditorBundle
