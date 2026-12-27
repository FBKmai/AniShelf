import Foundation

/// Synchronous so a transition and its checkpoint cannot interleave on the engine actor.
struct ResumeDataStore: Sendable {
    private let directory: URL

    init(root: URL = .applicationSupportDirectory) {
        directory = root.appending(path: "ResumeData", directoryHint: .isDirectory)
    }

    func save(_ data: Data, for jobID: UUID) throws {
        guard !data.isEmpty else { return try remove(for: jobID) }
        try write(data, to: file(jobID))
    }

    func load(for jobID: UUID) throws -> Data? {
        do { return try Data(contentsOf: file(jobID)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func remove(for jobID: UUID) throws {
        try removeIfPresent(file(jobID))
    }

    // Keep the restart request and entity validator under the same protection as
    // the opaque resume data. taskDescription only ever contains the job UUID.
    func saveJob(_ job: DirectFileJob) throws {
        try write(JSONEncoder().encode(job), to: jobFile(job.id))
    }

    func loadJobs() throws -> [UUID: DirectFileJob] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile { return [:] }
          catch CocoaError.fileNoSuchFile { return [:] }
        var jobs: [UUID: DirectFileJob] = [:]
        for file in files where file.pathExtension == "job" {
            // A malformed per-job checkpoint must not block the entire queue,
            // including HLS. Propagate actual read errors (e.g. protected data).
            let data = try Data(contentsOf: file)
            guard let job = try? JSONDecoder().decode(DirectFileJob.self, from: data),
                  file.lastPathComponent == jobFile(job.id).lastPathComponent else { continue }
            jobs[job.id] = job
        }
        return jobs
    }

    func removeJob(_ id: UUID) throws {
        try remove(for: id)
        try removeIfPresent(jobFile(id))
    }

    private func jobFile(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).job")
    }

    private func file(_ id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).resume")
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.excludeFromBackup(directory)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try Self.excludeFromBackup(url)
    }

    static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { }
    }
}
