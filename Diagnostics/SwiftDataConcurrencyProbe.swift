#if DEBUG
import Foundation
import SwiftData

struct ProbeWorkDTO: Sendable, Equatable {
    let sequence: Int
    let title: String
}

@Model final class ProbeWorkRecord {
    var sequence: Int
    var title: String

    init(_ work: ProbeWorkDTO) {
        sequence = work.sequence
        title = work.title
    }
}

@ModelActor actor ProbeModelStore {
    func write(_ work: ProbeWorkDTO) throws {
        modelContext.insert(ProbeWorkRecord(work))
        try modelContext.save()
    }

    func readAll() throws -> [ProbeWorkDTO] {
        let descriptor = FetchDescriptor<ProbeWorkRecord>(sortBy: [SortDescriptor(\.sequence)])
        return try modelContext.fetch(descriptor).map {
            ProbeWorkDTO(sequence: $0.sequence, title: $0.title)
        }
    }
}

struct SwiftDataConcurrencyProbe: Sendable {
    func run(writeCount: Int = 20) async -> ProbeReport {
        let start = ContinuousClock.now
        func report(_ passed: Bool, _ detail: String) -> ProbeReport {
            ProbeReport(probeName: "SwiftDataConcurrencyProbe", passed: passed, detail: detail, since: start)
        }

        guard writeCount > 0 else { return report(false, "Expected a positive write count.") }
        let expected = (0..<writeCount).map { ProbeWorkDTO(sequence: $0, title: "Work \($0)") }
        do {
            let snapshot = try await writeAndReopen(expected)
            guard snapshot == expected else { return report(false, "DTO mismatch after reopening the store.") }

            // An in-memory container cannot persist across recreation. Restore only from value types.
            let restored = ProbeModelStore(modelContainer: try makeContainer())
            guard try await restored.readAll().isEmpty else { return report(false, "New container was not empty.") }
            for work in snapshot {
                try Task.checkCancellation()
                try await restored.write(work)
            }
            guard try await restored.readAll() == expected else { return report(false, "DTO restore mismatch.") }
            return report(true, "Verified \(writeCount) concurrent writes, store reopen and in-memory DTO restore.")
        } catch {
            return report(false, Task.isCancelled ? "Cancelled." : "SwiftData in-memory operation failed.")
        }
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        return try ModelContainer(for: ProbeWorkRecord.self, configurations: configuration)
    }

    private func writeAndReopen(_ works: [ProbeWorkDTO]) async throws -> [ProbeWorkDTO] {
        let container = try makeContainer()
        let writer = ProbeModelStore(modelContainer: container)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for work in works {
                group.addTask {
                    try Task.checkCancellation()
                    try await writer.write(work)
                }
            }
            try await group.waitForAll()
        }
        // A new model context must see the saved rows, not just the writer's registered objects.
        let reader = ProbeModelStore(modelContainer: container)
        return try await reader.readAll()
    }
}
#endif
