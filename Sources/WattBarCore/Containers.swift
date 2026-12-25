import Foundation

/// One reading of a container's counters, as the Docker Engine reports them.
public struct ContainerSample: Sendable, Equatable {
    public let id: String
    public let name: String
    /// CPU time the container has used since it started.
    public let cpuNanoseconds: UInt64
    public let memoryBytes: UInt64

    public init(id: String, name: String, cpuNanoseconds: UInt64, memoryBytes: UInt64) {
        self.id = id
        self.name = name
        self.cpuNanoseconds = cpuNanoseconds
        self.memoryBytes = memoryBytes
    }
}

/// What one container is using.
public struct ContainerUsage: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// CPU time over the interval as a percentage of one core. nil until
    /// there is an interval: on first sighting, or after a restart.
    public let cpuPercent: Double?
    public let memoryBytes: UInt64

    public init(id: String, name: String, cpuPercent: Double?, memoryBytes: UInt64) {
        self.id = id
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }

    public var megabytes: Double {
        Double(memoryBytes) / AppMemory.bytesPerMegabyte
    }
}

/// The running containers, and the app whose VM runs them when that is
/// known. Without a host there is no app row to take the containers out of,
/// so they are listed on their own and not among the apps.
public struct HostedContainers: Sendable, Equatable {
    public let host: String?
    public let usage: [ContainerUsage]

    public init(host: String?, usage: [ContainerUsage]) {
        self.host = host
        self.usage = usage
    }
}

/// Reads what WattBar needs out of Docker Engine API responses. Parsing
/// only: the socket lives with the caller.
public enum DockerAPI {
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let lineEnd = Data("\r\n".utf8)

    /// The body of a successful HTTP response, reassembled if it came in
    /// chunks. nil for anything else: an error status, or a response cut off
    /// before its headers ended.
    public static func body(ofResponse data: Data) -> Data? {
        guard let split = data.range(of: headerEnd),
              let head = String(data: data[data.startIndex..<split.lowerBound], encoding: .utf8)
        else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let status = lines[0].split(separator: " ")
        guard status.count >= 2, status[1] == "200" else { return nil }

        let body = data[split.upperBound...]
        let isChunked = lines.dropFirst().contains {
            let header = $0.lowercased()
            return header.hasPrefix("transfer-encoding:") && header.contains("chunked")
        }
        return isChunked ? dechunked(body) : Data(body)
    }

    /// Each chunk is its length in hex on a line of its own, then that many
    /// bytes, then a line end; a zero length ends the body.
    private static func dechunked(_ body: Data) -> Data? {
        var result = Data()
        var cursor = body.startIndex
        while let sizeLineEnd = body.range(of: lineEnd, in: cursor..<body.endIndex) {
            let sizeField = String(decoding: body[cursor..<sizeLineEnd.lowerBound], as: UTF8.self)
            // A chunk extension, if any, follows a semicolon.
            guard let size = Int(sizeField.split(separator: ";").first ?? "", radix: 16) else {
                return nil
            }
            if size == 0 { return result }
            let chunkStart = sizeLineEnd.upperBound
            guard let chunkEnd = body.index(chunkStart, offsetBy: size, limitedBy: body.endIndex)
            else { return nil }
            result.append(body[chunkStart..<chunkEnd])
            guard let next = body.index(chunkEnd, offsetBy: lineEnd.count, limitedBy: body.endIndex)
            else { return nil }
            cursor = next
        }
        return nil
    }

    private struct ListEntry: Decodable {
        let id: String

        enum CodingKeys: String, CodingKey {
            case id = "Id"
        }
    }

    /// The ids of the running containers, from `GET /containers/json`.
    public static func containerIDs(fromList data: Data) -> [String]? {
        (try? JSONDecoder().decode([ListEntry].self, from: data))?.map(\.id)
    }

    private struct Stats: Decodable {
        struct CPU: Decodable {
            struct Usage: Decodable {
                let total_usage: UInt64
            }

            let cpu_usage: Usage?
        }

        struct Memory: Decodable {
            let usage: UInt64?
            let stats: [String: UInt64]?
        }

        let id: String
        let name: String
        let cpu_stats: CPU
        let memory_stats: Memory
    }

    /// One container's counters, from `GET /containers/{id}/stats`. nil when
    /// the counters are missing, as they are for a container that stopped
    /// between being listed and being asked about.
    ///
    /// Memory is counted the way `docker stats` counts it: usage less the
    /// file cache the kernel could drop at once, which cgroup v2 calls
    /// `inactive_file` and v1 `total_inactive_file`.
    public static func sample(fromStats data: Data) -> ContainerSample? {
        guard let stats = try? JSONDecoder().decode(Stats.self, from: data),
              let cpu = stats.cpu_stats.cpu_usage,
              let usage = stats.memory_stats.usage
        else { return nil }
        let reclaimable = stats.memory_stats.stats?["inactive_file"]
            ?? stats.memory_stats.stats?["total_inactive_file"]
            ?? 0
        return ContainerSample(
            id: stats.id,
            name: stats.name.hasPrefix("/") ? String(stats.name.dropFirst()) : stats.name,
            cpuNanoseconds: cpu.total_usage,
            memoryBytes: usage > reclaimable ? usage - reclaimable : 0
        )
    }
}

/// Turns successive container readings into CPU use over the interval
/// between them. Holds the previous reading; does no I/O.
public struct ContainerTracker: Sendable {
    private static let nanosecondsPerSecond = 1e9

    private var previous: [String: UInt64] = [:]
    private var previousTime: ContinuousClock.Instant?

    public init() {}

    /// Discards the previous reading, so the next one is a fresh baseline
    /// rather than an average over however long sampling was paused.
    public mutating func reset() {
        previous.removeAll(keepingCapacity: true)
        previousTime = nil
    }

    public mutating func usage(
        samples: [ContainerSample], now: ContinuousClock.Instant
    ) -> [ContainerUsage] {
        defer {
            previous = Dictionary(
                samples.map { ($0.id, $0.cpuNanoseconds) }, uniquingKeysWith: { _, last in last }
            )
            previousTime = now
        }
        let wallSeconds = previousTime.map { $0.duration(to: now).timeInterval } ?? 0
        return samples.map { sample in
            var cpuPercent: Double?
            // A counter below its last value belongs to a container that
            // restarted in between; it has no interval yet.
            if wallSeconds > 0, let before = previous[sample.id], sample.cpuNanoseconds >= before {
                let cpuSeconds = Double(sample.cpuNanoseconds - before) / Self.nanosecondsPerSecond
                cpuPercent = cpuSeconds / wallSeconds * 100
            }
            return ContainerUsage(
                id: sample.id, name: sample.name,
                cpuPercent: cpuPercent, memoryBytes: sample.memoryBytes
            )
        }
    }
}

/// Puts containers among the apps. The app that hosts them is one process
/// running a whole VM, so its row says nothing about which container is
/// busy; these take each container's use out of that row and give it a row
/// of its own. What is left is the VM itself: its kernel, its caches, and
/// the host app's own processes.
public enum ContainerSplit {
    private static func remainderName(_ host: String) -> String {
        "\(host) VM"
    }

    public static func power(_ apps: [AppPower], containers: HostedContainers?) -> [AppPower] {
        let measured = (containers?.usage ?? []).compactMap { container in
            container.cpuPercent.map { (name: container.name, cpuPercent: $0) }
        }
        guard let host = containers?.host, !measured.isEmpty,
              let hostIndex = apps.firstIndex(where: { $0.kind == .app && $0.name == host })
        else { return apps }
        let hostRow = apps[hostIndex]
        guard hostRow.cpuPercent > 0 else { return apps }

        // The containers' clock and the host's are read at different
        // moments, so the containers can briefly add up to more than the
        // process that runs them. Scale them to fit rather than invent CPU.
        let claimed = measured.reduce(0) { $0 + $1.cpuPercent }
        let scale = claimed > hostRow.cpuPercent ? hostRow.cpuPercent / claimed : 1
        let rows = measured.map { container in
            let cpuPercent = container.cpuPercent * scale
            return AppPower(
                name: container.name,
                watts: hostRow.watts * cpuPercent / hostRow.cpuPercent,
                cpuPercent: cpuPercent,
                kind: .container
            )
        }

        var result = apps
        let remainingCPU = hostRow.cpuPercent - rows.reduce(0) { $0 + $1.cpuPercent }
        if remainingCPU > 0 {
            result[hostIndex] = AppPower(
                name: remainderName(host),
                watts: max(0, hostRow.watts - rows.reduce(0) { $0 + $1.watts }),
                cpuPercent: remainingCPU,
                kind: .containerHost
            )
        } else {
            result.remove(at: hostIndex)
        }
        return result + rows
    }

    /// Unlike CPU, memory is not scaled to fit: a container's figure is
    /// measured inside the VM, so when the containers hold more than the
    /// host process shows, it is the host's figure that falls short.
    public static func memory(_ apps: [AppMemory], containers: HostedContainers?) -> [AppMemory] {
        let holding = (containers?.usage ?? []).filter { $0.memoryBytes > 0 }
        guard let host = containers?.host, !holding.isEmpty,
              let hostIndex = apps.firstIndex(where: { $0.kind == .app && $0.name == host })
        else { return apps }

        let claimed = holding.reduce(0) { $0 + $1.memoryBytes }
        var result = apps
        if apps[hostIndex].bytes > claimed {
            result[hostIndex] = AppMemory(
                name: remainderName(host), bytes: apps[hostIndex].bytes - claimed, kind: .containerHost
            )
        } else {
            result.remove(at: hostIndex)
        }
        return result + holding.map {
            AppMemory(name: $0.name, bytes: $0.memoryBytes, kind: .container)
        }
    }

    /// The containers for a list of their own: busiest first, then largest.
    /// One with no CPU interval yet ranks as idle.
    public static func ranked(_ containers: [ContainerUsage], topCount: Int) -> [ContainerUsage] {
        containers
            .sorted {
                let (left, right) = ($0.cpuPercent ?? 0, $1.cpuPercent ?? 0)
                return left != right ? left > right : $0.memoryBytes > $1.memoryBytes
            }
            .prefix(topCount)
            .map { $0 }
    }
}
