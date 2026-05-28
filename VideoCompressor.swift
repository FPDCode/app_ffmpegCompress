import SwiftUI
import UniformTypeIdentifiers
import AppKit

// MARK: - App entry

@main
struct VideoCompressorApp: App {
    var body: some Scene {
        WindowGroup("Video Compressor") {
            ContentView()
                .frame(minWidth: 640, minHeight: 480)
        }
        .windowResizability(.contentMinSize)
    }
}

// MARK: - Model

enum Quality: String, CaseIterable, Identifiable {
    case high = "High Quality"
    case balanced = "Balanced"
    case small = "Small Size"

    var id: String { rawValue }

    var crf: Int {
        switch self {
        case .high: return 20
        case .balanced: return 24
        case .small: return 28
        }
    }

    var preset: String {
        switch self {
        case .high: return "slow"
        case .balanced: return "medium"
        case .small: return "medium"
        }
    }

    var audioBitrate: String {
        switch self {
        case .high: return "192k"
        case .balanced: return "128k"
        case .small: return "96k"
        }
    }
}

struct CompressionJob: Identifiable {
    let id = UUID()
    let url: URL
    var inputSize: Int64 = 0
    var outputSize: Int64 = 0
    var progress: Double = 0
    var status: Status = .pending
    var outputURL: URL?

    enum Status: Equatable {
        case pending
        case running
        case done
        case failed(String)

        var label: String {
            switch self {
            case .pending: return "Pending"
            case .running: return "Compressing…"
            case .done: return "Done"
            case .failed(let msg): return "Error: \(msg)"
            }
        }
    }
}

// MARK: - Compression engine

@MainActor
final class CompressionManager: ObservableObject {
    @Published var jobs: [CompressionJob] = []
    @Published var isProcessing = false
    @Published var ffmpegPath: URL?
    @Published var ffprobePath: URL?
    @Published var missingTools = false

    private var currentProcess: Process?

    init() {
        ffmpegPath = Self.locate("ffmpeg")
        ffprobePath = Self.locate("ffprobe")
        missingTools = ffmpegPath == nil
    }

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "flv",
        "wmv", "mpg", "mpeg", "ts", "3gp", "hevc", "mts"
    ]

    func addFiles(_ urls: [URL]) {
        let existing = Set(jobs.map { $0.url.path })
        for url in urls {
            guard !existing.contains(url.path) else { continue }
            guard Self.videoExtensions.contains(url.pathExtension.lowercased()) else { continue }
            var job = CompressionJob(url: url)
            job.inputSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            jobs.append(job)
        }
    }

    func clear() {
        guard !isProcessing else { return }
        jobs.removeAll()
    }

    func remove(_ job: CompressionJob) {
        guard !isProcessing else { return }
        jobs.removeAll { $0.id == job.id }
    }

    func revealInFinder(_ job: CompressionJob) {
        guard let url = job.outputURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func cancel() {
        currentProcess?.terminate()
    }

    func startCompression(quality: Quality, replaceOriginal: Bool) {
        guard !isProcessing, let ffmpeg = ffmpegPath else { return }
        isProcessing = true
        let ffprobe = ffprobePath
        let snapshot = jobs
        Task.detached { [weak self] in
            for job in snapshot {
                guard let self = self else { return }
                if case .done = job.status { continue }
                await self.run(jobID: job.id,
                               ffmpeg: ffmpeg,
                               ffprobe: ffprobe,
                               quality: quality,
                               replaceOriginal: replaceOriginal)
            }
            await MainActor.run {
                self?.isProcessing = false
                self?.currentProcess = nil
            }
        }
    }

    private func run(jobID: UUID,
                     ffmpeg: URL,
                     ffprobe: URL?,
                     quality: Quality,
                     replaceOriginal: Bool) async {
        guard let inputURL = await self.url(forJob: jobID) else { return }

        let duration: Double = await Task.detached {
            guard let ffprobe else { return 0 }
            return Self.probeDuration(url: inputURL, ffprobe: ffprobe)
        }.value

        let finalURL = Self.finalOutputURL(for: inputURL, replaceOriginal: replaceOriginal)
        let tempURL = Self.tempOutputURL(for: inputURL)
        let outputURL = tempURL

        await MainActor.run {
            self.update(jobID: jobID) { $0.status = .running; $0.progress = 0 }
        }

        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = [
            "-y",
            "-i", inputURL.path,
            "-c:v", "libx264",
            "-preset", quality.preset,
            "-crf", String(quality.crf),
            "-pix_fmt", "yuv420p",
            "-c:a", "aac",
            "-b:a", quality.audioBitrate,
            "-movflags", "+faststart",
            "-progress", "pipe:1",
            "-nostats",
            outputURL.path
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        await MainActor.run { self.currentProcess = process }

        var stderrBuffer = Data()
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            stderrBuffer.append(data)
            if stderrBuffer.count > 64_000 {
                stderrBuffer.removeFirst(stderrBuffer.count - 64_000)
            }
        }

        var progressBuffer = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            guard let chunk = String(data: data, encoding: .utf8) else { return }
            progressBuffer.append(chunk)
            while let newline = progressBuffer.firstIndex(of: "\n") {
                let line = String(progressBuffer[..<newline])
                progressBuffer.removeSubrange(...newline)
                if line.hasPrefix("out_time_ms="), duration > 0 {
                    let value = line.dropFirst("out_time_ms=".count)
                    if let micros = Double(value) {
                        let progress = min(1.0, (micros / 1_000_000) / duration)
                        Task { @MainActor in
                            self?.update(jobID: jobID) { $0.progress = progress }
                        }
                    }
                } else if line.hasPrefix("out_time_us="), duration > 0 {
                    let value = line.dropFirst("out_time_us=".count)
                    if let micros = Double(value) {
                        let progress = min(1.0, (micros / 1_000_000) / duration)
                        Task { @MainActor in
                            self?.update(jobID: jobID) { $0.progress = progress }
                        }
                    }
                }
            }
        }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            await MainActor.run {
                self.update(jobID: jobID) { $0.status = .failed("Could not start ffmpeg") }
            }
            return
        }

        await Task.detached { process.waitUntilExit() }.value

        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        let exitCode = process.terminationStatus

        var finalizeError: String?
        var resolvedFinalURL = finalURL
        if exitCode == 0 {
            do {
                resolvedFinalURL = try Self.finalize(tempURL: tempURL,
                                                    finalURL: finalURL,
                                                    inputURL: inputURL,
                                                    replaceOriginal: replaceOriginal)
            } catch {
                finalizeError = error.localizedDescription
                try? FileManager.default.removeItem(at: tempURL)
            }
        } else {
            try? FileManager.default.removeItem(at: tempURL)
        }

        let outputSize: Int64 = (try? resolvedFinalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        await MainActor.run {
            self.update(jobID: jobID) { job in
                if exitCode == 0, finalizeError == nil {
                    job.status = .done
                    job.progress = 1.0
                    job.outputURL = resolvedFinalURL
                    job.outputSize = outputSize
                } else if let finalizeError {
                    job.status = .failed(finalizeError)
                } else {
                    let stderrText = String(data: stderrBuffer, encoding: .utf8) ?? ""
                    let lastLine = stderrText.split(separator: "\n").last.map(String.init) ?? "exit \(exitCode)"
                    job.status = .failed(lastLine)
                }
            }
        }
    }

    private func url(forJob id: UUID) -> URL? {
        jobs.first(where: { $0.id == id })?.url
    }

    private func update(jobID: UUID, _ change: (inout CompressionJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        change(&jobs[index])
    }

    // MARK: - Helpers

    nonisolated private static func locate(_ name: String) -> URL? {
        // 1) Prefer the binary bundled inside the .app — works offline,
        //    no Homebrew dependency.
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: name),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        if let resources = Bundle.main.resourceURL {
            let candidate = resources.appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }

        // 2) Fall back to a system install (Homebrew, MacPorts, etc.).
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/opt/local/bin/\(name)",
            "/usr/bin/\(name)"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        // Fall back to `/usr/bin/env which`
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", name]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let path = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !path.isEmpty,
               FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        } catch {
            return nil
        }
        return nil
    }

    nonisolated private static func probeDuration(url: URL, ffprobe: URL) -> Double {
        let process = Process()
        process.executableURL = ffprobe
        process.arguments = [
            "-v", "error",
            "-show_entries", "format=duration",
            "-of", "default=noprint_wrappers=1:nokey=1",
            url.path
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if let str = String(data: data, encoding: .utf8) {
                return Double(str.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            }
        } catch {
            return 0
        }
        return 0
    }

    nonisolated private static func finalOutputURL(for input: URL, replaceOriginal: Bool) -> URL {
        let dir = input.deletingLastPathComponent()
        let base = input.deletingPathExtension().lastPathComponent
        if replaceOriginal {
            // Final destination shares the original's basename with an .mp4 extension.
            return dir.appendingPathComponent("\(base).mp4")
        }
        var candidate = dir.appendingPathComponent("\(base)_compressed.mp4")
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base)_compressed_\(counter).mp4")
            counter += 1
        }
        return candidate
    }

    nonisolated private static func tempOutputURL(for input: URL) -> URL {
        let dir = input.deletingLastPathComponent()
        let base = input.deletingPathExtension().lastPathComponent
        let token = UUID().uuidString.prefix(8)
        return dir.appendingPathComponent(".\(base).compressing-\(token).mp4")
    }

    /// Moves the temp encoder output into place, deleting the original when
    /// `replaceOriginal` is set. Returns the URL of the resulting file.
    nonisolated private static func finalize(tempURL: URL,
                                             finalURL: URL,
                                             inputURL: URL,
                                             replaceOriginal: Bool) throws -> URL {
        let fm = FileManager.default
        if replaceOriginal {
            // Remove the source first (it may share or differ from finalURL).
            if fm.fileExists(atPath: inputURL.path) {
                try fm.removeItem(at: inputURL)
            }
            if fm.fileExists(atPath: finalURL.path) {
                try fm.removeItem(at: finalURL)
            }
            try fm.moveItem(at: tempURL, to: finalURL)
        } else {
            // Non-overwrite path: pick a fresh name if something raced in.
            var target = finalURL
            let dir = finalURL.deletingLastPathComponent()
            let base = finalURL.deletingPathExtension().lastPathComponent
            var counter = 1
            while fm.fileExists(atPath: target.path) {
                target = dir.appendingPathComponent("\(base)_\(counter).mp4")
                counter += 1
            }
            try fm.moveItem(at: tempURL, to: target)
            return target
        }
        return finalURL
    }
}

// MARK: - UI

struct ContentView: View {
    @StateObject private var manager = CompressionManager()
    @State private var quality: Quality = .balanced
    @State private var replaceOriginal: Bool = false
    @State private var isTargeted = false
    @State private var showReplaceConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            dropZone
                .padding(16)
            footer
        }
        .alert("ffmpeg not found",
               isPresented: .constant(manager.missingTools)) {
            Button("OK") { manager.missingTools = false }
        } message: {
            Text("Install with: brew install ffmpeg\n\nChecked /opt/homebrew/bin, /usr/local/bin, and your PATH.")
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: "film.stack")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 0) {
                Text("Video Compressor").font(.headline)
                Text("Drag in videos, pick a quality, press Compress.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $replaceOriginal) {
                Label("Replace original", systemImage: replaceOriginal
                      ? "exclamationmark.arrow.triangle.2.circlepath"
                      : "arrow.triangle.2.circlepath")
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("Delete the dropped file and replace it with the compressed .mp4.")
            .disabled(manager.isProcessing)
            .foregroundStyle(replaceOriginal ? .orange : .primary)

            Picker("Quality", selection: $quality) {
                ForEach(Quality.allCases) { q in
                    Text(q.rawValue).tag(q)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 160)
            .disabled(manager.isProcessing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var dropZone: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isTargeted ? Color.accentColor : Color.secondary.opacity(0.35),
                    style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                )
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(isTargeted ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.05))
                )

            if manager.jobs.isEmpty {
                emptyState
            } else {
                jobList
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            handleDrop(providers: providers)
            return true
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop video files here")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("MP4 · MOV · MKV · AVI · WebM · M4V · …")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Button("Choose Files…") { openPanel() }
                .buttonStyle(.borderless)
                .padding(.top, 4)
        }
        .padding(24)
    }

    private var jobList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(manager.jobs) { job in
                    JobRow(job: job,
                           onReveal: { manager.revealInFinder(job) },
                           onRemove: { manager.remove(job) })
                }
            }
            .padding(12)
        }
    }

    private var footer: some View {
        HStack {
            Button(role: .destructive) {
                manager.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .disabled(manager.jobs.isEmpty || manager.isProcessing)

            Button {
                openPanel()
            } label: {
                Label("Add Files", systemImage: "plus")
            }
            .disabled(manager.isProcessing)

            Spacer()

            if manager.isProcessing {
                Button(role: .destructive) {
                    manager.cancel()
                } label: {
                    Label("Cancel", systemImage: "stop.fill")
                }
            }

            Button {
                if replaceOriginal {
                    showReplaceConfirm = true
                } else {
                    manager.startCompression(quality: quality, replaceOriginal: false)
                }
            } label: {
                Label(manager.isProcessing ? "Compressing…" : "Compress",
                      systemImage: "wand.and.stars")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return)
            .disabled(manager.jobs.isEmpty || manager.isProcessing || manager.ffmpegPath == nil)
        }
        .padding(16)
        .background(.regularMaterial)
        .confirmationDialog(
            "Replace \(manager.jobs.count) original file\(manager.jobs.count == 1 ? "" : "s")?",
            isPresented: $showReplaceConfirm,
            titleVisibility: .visible
        ) {
            Button("Replace Originals", role: .destructive) {
                manager.startCompression(quality: quality, replaceOriginal: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The dropped files will be deleted and replaced with the compressed .mp4 versions. This can't be undone.")
        }
    }

    // MARK: Helpers

    private func handleDrop(providers: [NSItemProvider]) {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url = url {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            manager.addFiles(urls)
        }
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.movie, .video, .quickTimeMovie, .mpeg4Movie]
        if panel.runModal() == .OK {
            manager.addFiles(panel.urls)
        }
    }
}

struct JobRow: View {
    let job: CompressionJob
    let onReveal: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                statusIcon
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.url.lastPathComponent)
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                trailingControls
            }
            if case .running = job.status {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
            } else if case .done = job.status {
                ProgressView(value: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.green)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch job.status {
        case .pending:
            Image(systemName: "video")
                .foregroundStyle(.secondary)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        switch job.status {
        case .done:
            Button(action: onReveal) {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
        case .pending:
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.borderless)
            .help("Remove")
        default:
            EmptyView()
        }
    }

    private var subtitle: String {
        switch job.status {
        case .done:
            let saved = job.inputSize - job.outputSize
            let pct: String
            if job.inputSize > 0 {
                let p = Double(saved) / Double(job.inputSize) * 100
                pct = String(format: "%.0f%%", max(p, 0))
            } else {
                pct = "—"
            }
            return "\(formatBytes(job.inputSize)) → \(formatBytes(job.outputSize))  ·  saved \(pct)"
        case .failed(let msg):
            return msg
        case .running:
            return "\(Int(job.progress * 100))%  ·  \(formatBytes(job.inputSize))"
        case .pending:
            return formatBytes(job.inputSize)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "—" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB, .useKB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
