import Foundation
import CoreServices

/// Lightweight FSEvents watcher for the vault directory.
/// Events are hints, not a reliable list of individual changed files.
final class VaultWatcher {
    private var stream: FSEventStreamRef?
    // nil means a directory change or lost events require a full rescan.
    private let onChanged: @Sendable (Set<String>?) -> Void

    init(url: URL, onChanged: @escaping @Sendable (Set<String>?) -> Void) {
        self.onChanged = onChanged
        start(url: url)
    }

    deinit {
        stop()
    }

    private func start(url: URL) {
        let pathsToWatch = [url.path] as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, flags, _ in
            guard let info = clientCallBackInfo else { return }
            let watcher = Unmanaged<VaultWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String],
                  paths.count == Int(numEvents) else { return watcher.onChanged(nil) }
            var changed = Set<String>()
            for (i, path) in paths.enumerated() {
                let rescan = flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0
                let directory = flags[i] & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
                let ignored = path.split(separator: "/").contains { $0 == ".git" || $0 == ".obsidian" }
                if rescan || (!ignored && directory) { return watcher.onChanged(nil) }
                guard !ignored else { continue }
                let ext = (path as NSString).pathExtension.lowercased()
                if ext == "md" || VaultImageIndex.mimeTypes[ext] != nil { changed.insert(path) }
            }
            if !changed.isEmpty { watcher.onChanged(changed) }
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            nil,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else { return }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
