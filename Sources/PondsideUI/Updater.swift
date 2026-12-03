import AppKit
import CryptoKit
import PondsideBridge
import os

/// Pondside's own updates. On launch it asks GitHub for the latest release
/// (once, quietly; nothing is said when there is none or the network is
/// down). A newer one is downloaded in the background, so that clicking the
/// status bar's badge (`UpdateBadge`) goes straight to the one password
/// prompt: the installer package runs with `installer`, keeping the
/// optional components chosen at the first install, and Pondside reopens
/// with the same scores.
///
/// The badge's life is timed here, so every window shows the same stage:
/// announced for a minute, then an icon for a few minutes, then gone. A
/// manual check (Pondside ▸ Check for Updates…) starts it again.
@MainActor
final class Updater {
    static let shared = Updater()
    static let didChange = Notification.Name("PondsideUpdaterDidChange")

    enum State: Equatable {
        case idle
        case available
        case downloading(Double?)
        case installing
    }

    /// How prominent the badge is.
    enum Stage: Equatable {
        case hidden
        /// The first minute: icon and words.
        case announced
        /// Then a few minutes as an icon (words again on hover).
        case icon
    }

    private(set) var release: AppUpdate.Release?
    private(set) var state: State = .idle
    private(set) var stage: Stage = .hidden
    /// Bumped each time the badge is announced, so views know to animate.
    private(set) var announcement = 0

    static let announcedFor: Duration = .seconds(60)
    static let iconFor: Duration = .seconds(5 * 60)

    private var stageTask: Task<Void, Never>?
    private var download: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?
    private var packageFile: URL?
    /// The person clicked while the package was still downloading.
    private var installWhenReady = false
    private let log = Logger(subsystem: "app.pondside", category: "update")

    static var currentVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// Only an installed Pondside updates itself: a build in `.build/` is
    /// replaced by building it again. `defaults write app.pondside.Pondside
    /// Pondside.updateFromAnywhere -bool YES` lifts this, for testing.
    private var canUpdate: Bool {
        let path = Bundle.main.bundleURL.standardizedFileURL.path
        return Self.currentVersion != nil && Bundle.main.bundleURL.pathExtension == "app"
            && (path == "/Applications/Pondside.app" || UserDefaults.standard.bool(forKey: "Pondside.updateFromAnywhere"))
    }

    private var automaticChecks: Bool {
        UserDefaults.standard.object(forKey: "Pondside.checkForUpdates") as? Bool ?? true
    }

    private static var arch: String {
        #if arch(arm64)
        "arm64"
        #else
        "x86_64"
        #endif
    }

    private static var cacheFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pondside/Updates", isDirectory: true)
    }

    // MARK: Checking

    /// A few seconds after launch, so the first engraving has the machine.
    func checkOnLaunch() {
        guard canUpdate, automaticChecks else { return }
        Task {
            try? await Task.sleep(for: .seconds(4))
            await self.check(userInitiated: false)
        }
    }

    /// Pondside ▸ Check for Updates…: always answers, in the status bar.
    func checkNow() {
        guard canUpdate else {
            flash("Updates install into /Applications/Pondside.app; this build is at \(Bundle.main.bundleURL.path)")
            return
        }
        if release != nil, state != .idle {
            announce()
            return
        }
        flash("Checking for updates...")
        Task { await self.check(userInitiated: true) }
    }

    private func check(userInitiated: Bool) async {
        guard let current = Self.currentVersion else { return }
        var request = URLRequest(url: AppUpdate.latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Pondside/\(current)", forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            data = body
        } catch {
            log.notice("update check failed: \(error.localizedDescription, privacy: .public)")
            if userInitiated { flash("Couldn't check for updates: \(error.localizedDescription)") }
            return
        }
        guard let found = AppUpdate.newerRelease(in: data, than: current, arch: Self.arch) else {
            if userInitiated { flash("Pondside \(current) is the latest version") }
            pruneCache(keeping: nil)
            return
        }
        release = found
        state = .available
        pruneCache(keeping: found.packageName)
        startDownload()
        announce()
    }

    // MARK: The badge's stages

    private func announce() {
        announcement += 1
        stage = .announced
        changed()
        scheduleStages()
    }

    private func scheduleStages() {
        stageTask?.cancel()
        stageTask = Task { [weak self] in
            try? await Task.sleep(for: Updater.announcedFor)
            guard !Task.isCancelled, let self else { return }
            self.stage = .icon
            self.changed()
            try? await Task.sleep(for: Updater.iconFor)
            guard !Task.isCancelled else { return }
            self.stage = .hidden
            self.changed()
        }
    }

    /// While it downloads for a click or installs, the badge stays and says so.
    private func holdBadge() {
        stageTask?.cancel()
        stage = .announced
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func flash(_ message: String) {
        let delegate = NSApp.delegate as? PondsideAppDelegate
        let controllers = delegate?.documentControllers ?? []
        let front = controllers.first { $0.window?.isKeyWindow == true } ?? controllers.first
        front?.flash(message)
    }

    // MARK: Downloading

    private func startDownload() {
        guard let release, download == nil, packageFile == nil else { return }
        let folder = Self.cacheFolder
        let destination = folder.appendingPathComponent(release.packageName)
        if FileManager.default.fileExists(atPath: destination.path) {
            verify(destination, for: release)
            return
        }
        let task = URLSession.shared.downloadTask(with: release.packageURL) { [weak self] temporary, response, error in
            // The temporary file is gone once this returns: move it first.
            var moved: Result<URL, Error>
            if let temporary, (response as? HTTPURLResponse)?.statusCode == 200 {
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: temporary, to: destination)
                    moved = .success(destination)
                } catch { moved = .failure(error) }
            } else {
                moved = .failure(error ?? URLError(.badServerResponse))
            }
            Task { @MainActor [moved] in self?.downloadFinished(moved, for: release) }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(fraction)
                self.changed()
            }
        }
        download = task
        task.resume()
    }

    private func downloadFinished(_ result: Result<URL, Error>, for release: AppUpdate.Release) {
        download = nil
        progressObservation = nil
        switch result {
        case .success(let file): verify(file, for: release)
        case .failure(let error):
            log.notice("update download failed: \(error.localizedDescription, privacy: .public)")
            failed("Couldn't download Pondside \(release.version): \(error.localizedDescription)")
        }
    }

    /// Checks the package against the release's SHA-256 off the main thread.
    private func verify(_ file: URL, for release: AppUpdate.Release) {
        guard let expected = release.sha256 else { ready(file); return }
        Task {
            let actual = await Task.detached(priority: .utility) { Self.sha256(of: file) }.value
            if actual == expected {
                self.ready(file)
            } else {
                try? FileManager.default.removeItem(at: file)
                self.failed("The download of Pondside \(release.version) was damaged; click to try again")
            }
        }
    }

    private nonisolated static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func ready(_ file: URL) {
        packageFile = file
        if installWhenReady { install() }
    }

    private func failed(_ message: String) {
        installWhenReady = false
        state = release == nil ? .idle : .available
        flash(message)
        if stage != .hidden { scheduleStages() }
        changed()
    }

    private func pruneCache(keeping name: String?) {
        let folder = Self.cacheFolder
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for file in files where file != name { try? FileManager.default.removeItem(at: folder.appendingPathComponent(file)) }
    }

    // MARK: Installing

    /// The badge's click: install now, or as soon as the download is in.
    func install() {
        guard let release, state != .installing else { return }
        holdBadge()
        guard let package = packageFile else {
            installWhenReady = true
            state = .downloading(download?.progress.fractionCompleted)
            changed()
            startDownload()
            return
        }
        installWhenReady = false
        state = .installing
        changed()
        let prompt = "Pondside wants to install version \(release.version)."
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.runInstaller(package: package, sha256: release.sha256 ?? "", prompt: prompt)
            }.value
            switch result {
            case .installed:
                try? FileManager.default.removeItem(at: package)
                self.relaunch()
            case .cancelled:
                self.state = .available
                self.scheduleStages()
                self.changed()
            case .failed(let why):
                self.log.error("update install failed: \(why, privacy: .public)")
                self.failed("Pondside \(release.version) didn't install: \(why)")
            }
        }
    }

    private enum InstallResult: Sendable { case installed, cancelled, failed(String) }

    /// `installer` as root, through the system's administrator prompt.
    private nonisolated static func runInstaller(package: URL, sha256: String, prompt: String) -> InstallResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", #"do shell script "/bin/sh -c " & quoted form of (item 1 of argv) & " pondside-update " & quoted form of (item 2 of argv) & " " & quoted form of (item 3 of argv) with prompt (item 4 of argv) with administrator privileges"#,
            "-e", "end run",
            AppUpdate.installScript, package.path, sha256, prompt,
        ]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return .failed(error.localizedDescription) }
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus == 0 { return .installed }
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if message.contains("(-128)") { return .cancelled }
        // osascript's "execution error: … (n)"; the script's own words are the useful part.
        let why = message.components(separatedBy: "execution error: ").last ?? message
        return .failed(why.replacingOccurrences(of: #"\s*\(-?\d+\)$"#, with: "", options: .regularExpression))
    }

    /// Waits for this process to end, then opens the new Pondside with the
    /// same scores. Quitting goes through the usual path, so pending saves
    /// and SuperCollider are flushed first.
    private func relaunch() {
        let delegate = NSApp.delegate as? PondsideAppDelegate
        let scores = (delegate?.documentControllers ?? []).map { $0.score.root.url.path }
        let app = Bundle.main.bundleURL.path
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", """
            pid="$1"; app="$2"; shift 2
            while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
            if [ "$#" -gt 0 ]; then exec /usr/bin/open -a "$app" "$@"; else exec /usr/bin/open "$app"; fi
            """, "pondside-relaunch", String(ProcessInfo.processInfo.processIdentifier), app] + scores
        do {
            try helper.run()
        } catch {
            failed("Pondside \(release?.version ?? "") is installed; quit and reopen Pondside to use it")
            return
        }
        NSApp.terminate(nil)
    }
}
