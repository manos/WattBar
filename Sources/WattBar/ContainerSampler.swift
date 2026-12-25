import Darwin
import Foundation
import WattBarCore

/// Asks a local Docker Engine what its containers are using, over the
/// engine's unix socket. Everything here is I/O; reading the responses and
/// the interval arithmetic live in the core.
final class ContainerSampler {
    /// Where an engine listens, and the app whose VM runs its containers
    /// when that is known. Only a known host can have the containers taken
    /// out of its row in the Apps list.
    private struct Engine {
        let socketPath: String
        let host: String?
    }

    private static let orbStackSocket = NSHomeDirectory() + "/.orbstack/run/docker.sock"

    /// The default sockets of OrbStack, Docker Desktop, and Colima, then the
    /// system-wide path whichever of them is active usually links to.
    private static let socketCandidates = [
        orbStackSocket,
        NSHomeDirectory() + "/.docker/run/docker.sock",
        NSHomeDirectory() + "/.colima/default/docker.sock",
        "/var/run/docker.sock",
    ]

    /// A healthy engine answers in milliseconds. One that does not answer
    /// within this is treated as absent, so a hung engine cannot stall the
    /// power readings that share this sampler's executor.
    private static let requestTimeout: Duration = .seconds(1)
    /// Far more than any response here needs; a guard against reading a
    /// runaway stream forever.
    private static let maxResponseBytes = 4 * 1_048_576

    private var tracker = ContainerTracker()

    /// Discards the previous reading, so the next sample is a fresh baseline.
    func reset() {
        tracker.reset()
    }

    /// The running containers and what each is using. nil when no engine
    /// answers, which is the normal case on a Mac without Docker.
    func sample() -> HostedContainers? {
        for engine in Self.engines() {
            guard let listResponse = Self.request("/containers/json", socketPath: engine.socketPath),
                  let list = DockerAPI.body(ofResponse: listResponse),
                  let ids = DockerAPI.containerIDs(fromList: list)
            else { continue }

            var samples: [ContainerSample] = []
            // The id goes into a request path, so take nothing but the hex
            // the engine is documented to hand out.
            for id in ids where id.allSatisfy(\.isHexDigit) {
                // No reply at all means the engine went away mid-round.
                guard let response = Self.request(
                    "/containers/\(id)/stats?stream=false&one-shot=true",
                    socketPath: engine.socketPath
                ) else { return nil }
                // A reply without counters is a container that has stopped.
                if let stats = DockerAPI.body(ofResponse: response),
                   let sample = DockerAPI.sample(fromStats: stats) {
                    samples.append(sample)
                }
            }
            return HostedContainers(
                host: engine.host, usage: tracker.usage(samples: samples, now: .now)
            )
        }
        return nil
    }

    private static func engines() -> [Engine] {
        var seen: Set<String> = []
        return socketCandidates.compactMap { candidate in
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            guard FileManager.default.fileExists(atPath: resolved),
                  seen.insert(resolved).inserted
            else { return nil }
            return Engine(
                socketPath: resolved,
                // The name the Apps list gives OrbStack's processes.
                host: resolved == orbStackSocket ? "OrbStack" : nil
            )
        }
    }

    /// One HTTP GET over the socket, returning the raw response. nil when
    /// the engine cannot be reached or does not finish answering in time.
    private static func request(_ path: String, socketPath: String) -> Data? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var timeout = timeval(tv_sec: Int(requestTimeout.components.seconds), tv_usec: 0)
        let timeoutSize = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, timeoutSize)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, timeoutSize)
        // A write to an engine that hung up must fail, not kill the app.
        var noSignal: Int32 = 1
        setsockopt(
            descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)
        )

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        // Strictly less: the path must keep its terminating zero.
        guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: pathBytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        // Connection: close, so the end of the response is the end of the
        // stream and there is no need to track its length.
        let message = Array("GET \(path) HTTP/1.1\r\nHost: docker\r\nConnection: close\r\n\r\n".utf8)
        var sent = 0
        while sent < message.count {
            let count = message[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
            guard count > 0 else { return nil }
            sent += count
        }

        let deadline = ContinuousClock.now + requestTimeout
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if count == 0 { return response }
            guard count > 0, ContinuousClock.now < deadline else { return nil }
            response.append(contentsOf: buffer[..<count])
            guard response.count <= maxResponseBytes else { return nil }
        }
    }
}
