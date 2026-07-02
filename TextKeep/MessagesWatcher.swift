import Foundation
import CoreServices
import AppKit

/// Watches the Messages directory for changes via FSEvents.
///
/// Watches the *directory* (not chat.db itself): SQLite rotates and atomically
/// replaces the -wal/-shm sidecar files, which silently kills a vnode watch on
/// a single file descriptor, while directory-level FSEvents keep firing.
/// Events arrive in bursts and are debounced; a low-frequency poll acts as a
/// backstop for dropped events; the stream is rebuilt across sleep/wake with
/// an immediate sweep on wake to catch everything that arrived while asleep.
///
/// `start()`/`stop()` must be called on the main thread. `onChange` is called
/// on a private serial queue.
final class MessagesDirectoryWatcher {
    private let directory: String
    private let queue = DispatchQueue(label: "com.proofbound.textkeep.dir-watcher", qos: .utility)
    private let onChange: () -> Void

    private var stream: FSEventStreamRef?
    private var pendingChange: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var started = false

    private let debounceInterval: DispatchTimeInterval = .milliseconds(250)
    private let pollInterval: DispatchTimeInterval = .seconds(4)

    init(directory: String, onChange: @escaping () -> Void) {
        self.directory = directory
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    func start() {
        guard !started else { return }
        started = true

        startStream()
        startPolling()

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.stopStream()
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.started else { return }
            self.startStream()
            self.queue.async { self.onChange() }
        })
    }

    func stop() {
        guard started else { return }
        started = false

        stopStream()
        // Drain any in-flight callback before the caller releases us. Safe
        // because stop() is main-thread only, never called on `queue`.
        queue.sync {}

        pollTimer?.cancel()
        pollTimer = nil

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
    }

    // MARK: - FSEvents stream

    private func startStream() {
        stopStream()

        // The retain/release callbacks make the stream hold a strong
        // reference to the watcher until the stream is fully torn down —
        // without them, an in-flight callback on `queue` can execute against
        // a freed watcher when teardown runs on the main thread (FSEvent-
        // StreamInvalidate does not wait for a callback that is already
        // executing). Consequence: deinit never runs while a stream exists,
        // so owners must call stop() explicitly (stopLiveToday does).
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info = info else { return nil }
                _ = Unmanaged<MessagesDirectoryWatcher>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info = info else { return }
                Unmanaged<MessagesDirectoryWatcher>.fromOpaque(info).release()
            },
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info = info else { return }
            Unmanaged<MessagesDirectoryWatcher>.fromOpaque(info)
                .takeUnretainedValue()
                .noteChange()
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [directory] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)
        ) else { return }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
    }

    private func stopStream() {
        guard let stream = stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    // MARK: - Debounce & polling

    /// Runs on `queue` (the stream is scheduled there).
    private func noteChange() {
        pendingChange?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange() }
        pendingChange = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval)
        timer.setEventHandler { [weak self] in self?.onChange() }
        timer.resume()
        pollTimer = timer
    }
}
