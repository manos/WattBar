import Foundation
import Testing
@testable import WattBarCore

private let megabyte: UInt64 = 1_048_576
private let nanosecondsPerSecond: UInt64 = 1_000_000_000

@Suite("Docker Engine responses")
struct DockerAPITests {
    private func response(_ head: String, body: String) -> Data {
        Data((head + "\r\n\r\n" + body).utf8)
    }

    @Test("a plain response gives up its body")
    func plainBody() {
        let data = response("HTTP/1.1 200 OK\r\nContent-Type: application/json", body: "[1,2]")
        #expect(DockerAPI.body(ofResponse: data) == Data("[1,2]".utf8))
    }

    @Test("a chunked response is reassembled")
    func chunkedBody() {
        let data = response(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked",
            body: "4\r\n[1,2\r\n3\r\n,3]\r\n0\r\n\r\n"
        )
        #expect(DockerAPI.body(ofResponse: data) == Data("[1,2,3]".utf8))
    }

    @Test("anything but success has no body worth reading")
    func errorStatusHasNoBody() {
        let data = response("HTTP/1.1 404 Not Found", body: #"{"message":"No such container"}"#)
        #expect(DockerAPI.body(ofResponse: data) == nil)
    }

    @Test("a response cut off before its headers end is not a response")
    func truncatedResponse() {
        #expect(DockerAPI.body(ofResponse: Data("HTTP/1.1 200 OK\r\nContent-Ty".utf8)) == nil)
    }

    @Test("the container list yields the ids to ask about")
    func containerIDs() {
        let list = Data(#"[{"Id":"aaa","Names":["/web"]},{"Id":"bbb","Names":["/db"]}]"#.utf8)
        #expect(DockerAPI.containerIDs(fromList: list) == ["aaa", "bbb"])
    }

    @Test("stats give CPU time and the memory docker itself reports, cache excluded")
    func statsSample() {
        let stats = Data("""
        {"id":"aaa","name":"/web",
         "cpu_stats":{"cpu_usage":{"total_usage":7000000000}},
         "memory_stats":{"usage":300,"stats":{"inactive_file":100}}}
        """.utf8)
        #expect(DockerAPI.sample(fromStats: stats) == ContainerSample(
            id: "aaa", name: "web", cpuNanoseconds: 7_000_000_000, memoryBytes: 200
        ))
    }

    @Test("an older engine names the reclaimable cache differently")
    func statsSampleOnCgroupV1() {
        let stats = Data("""
        {"id":"aaa","name":"/web",
         "cpu_stats":{"cpu_usage":{"total_usage":1}},
         "memory_stats":{"usage":300,"stats":{"total_inactive_file":50}}}
        """.utf8)
        #expect(DockerAPI.sample(fromStats: stats)?.memoryBytes == 250)
    }

    @Test("a container that stopped mid-request reports no counters and is skipped")
    func statsWithoutCounters() {
        let stats = Data(#"{"id":"aaa","name":"/web","cpu_stats":{},"memory_stats":{}}"#.utf8)
        #expect(DockerAPI.sample(fromStats: stats) == nil)
    }
}

@Suite("Container CPU tracking")
struct ContainerTrackerTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant {
        start.advanced(by: .seconds(seconds))
    }

    private func sample(_ id: String, cpuSeconds: UInt64, megabytes: UInt64 = 10) -> ContainerSample {
        ContainerSample(
            id: id, name: id, cpuNanoseconds: cpuSeconds * nanosecondsPerSecond,
            memoryBytes: megabytes * megabyte
        )
    }

    @Test("memory shows at once, but CPU use needs an interval")
    func firstSightingHasNoCPU() {
        var tracker = ContainerTracker()
        let usage = tracker.usage(samples: [sample("web", cpuSeconds: 500, megabytes: 64)], now: at(0))
        #expect(usage.map(\.cpuPercent) == [nil])
        #expect(usage.map(\.megabytes) == [64])
    }

    @Test("CPU use is a percentage of one core over the interval")
    func cpuPercentOverInterval() {
        var tracker = ContainerTracker()
        _ = tracker.usage(samples: [sample("web", cpuSeconds: 10), sample("db", cpuSeconds: 4)], now: at(0))
        let usage = tracker.usage(
            samples: [sample("web", cpuSeconds: 13), sample("db", cpuSeconds: 5)], now: at(2)
        )
        #expect(usage.map(\.cpuPercent) == [150, 50])
    }

    @Test("a counter that went backwards is a restarted container, not negative work")
    func restartedContainer() {
        var tracker = ContainerTracker()
        _ = tracker.usage(samples: [sample("web", cpuSeconds: 100)], now: at(0))
        let usage = tracker.usage(samples: [sample("web", cpuSeconds: 1)], now: at(1))
        #expect(usage.map(\.cpuPercent) == [nil])
    }

    @Test("reset forgets the interval, so a pause is not averaged over")
    func resetForgetsTheInterval() {
        var tracker = ContainerTracker()
        _ = tracker.usage(samples: [sample("web", cpuSeconds: 0)], now: at(0))
        tracker.reset()
        let usage = tracker.usage(samples: [sample("web", cpuSeconds: 60)], now: at(3600))
        #expect(usage.map(\.cpuPercent) == [nil])
    }
}

@Suite("Containers in the Apps list")
struct ContainerSplitTests {
    private func container(_ name: String, cpu: Double?, megabytes: UInt64 = 0) -> ContainerUsage {
        ContainerUsage(id: name, name: name, cpuPercent: cpu, memoryBytes: megabytes * megabyte)
    }

    @Test("containers take their CPU use and watts out of the app whose VM runs them")
    func cpuComesOutOfTheHost() {
        let rows = ContainerSplit.power(
            [
                AppPower(name: "Xcode", watts: 5, cpuPercent: 50),
                AppPower(name: "OrbStack", watts: 10, cpuPercent: 100),
            ],
            containers: HostedContainers(host: "OrbStack", usage: [
                container("db", cpu: 60), container("web", cpu: 10),
            ])
        )
        #expect(rows == [
            AppPower(name: "Xcode", watts: 5, cpuPercent: 50),
            AppPower(name: "OrbStack VM", watts: 3, cpuPercent: 30, kind: .containerHost),
            AppPower(name: "db", watts: 6, cpuPercent: 60, kind: .container),
            AppPower(name: "web", watts: 1, cpuPercent: 10, kind: .container),
        ])
        // Nothing is created or lost by the split.
        #expect(rows.reduce(0) { $0 + $1.watts } == 15)
    }

    @Test("containers cannot claim more CPU than the VM's process was seen to use")
    func cpuIsCappedAtTheHost() {
        // The two clocks are read at different moments, so the containers
        // can briefly add up to more than their host. Scale them to fit.
        let rows = ContainerSplit.power(
            [AppPower(name: "OrbStack", watts: 10, cpuPercent: 100)],
            containers: HostedContainers(host: "OrbStack", usage: [
                container("db", cpu: 150), container("web", cpu: 50),
            ])
        )
        #expect(rows.first { $0.name == "db" }?.cpuPercent == 75)
        #expect(rows.first { $0.name == "web" }?.cpuPercent == 25)
        #expect(rows.reduce(0) { $0 + $1.watts } == 10)
    }

    @Test("a container with no CPU interval yet waits its turn")
    func containersWithoutCPUAreLeftOut() {
        let apps = [AppPower(name: "OrbStack", watts: 10, cpuPercent: 100)]
        let rows = ContainerSplit.power(
            apps, containers: HostedContainers(host: "OrbStack", usage: [container("db", cpu: nil)])
        )
        #expect(rows == apps)
    }

    @Test("with no known host there is no row to take the containers out of")
    func unknownHostLeavesAppsAlone() {
        let apps = [AppPower(name: "Docker", watts: 10, cpuPercent: 100)]
        #expect(ContainerSplit.power(
            apps, containers: HostedContainers(host: nil, usage: [container("db", cpu: 60)])
        ) == apps)
        #expect(ContainerSplit.power(
            apps, containers: HostedContainers(host: "OrbStack", usage: [container("db", cpu: 60)])
        ) == apps)
        #expect(ContainerSplit.power(apps, containers: nil) == apps)
    }

    @Test("containers take their memory out of the host too, leaving the VM's own")
    func memoryComesOutOfTheHost() {
        let rows = ContainerSplit.memory(
            [
                AppMemory(name: "Safari", bytes: 900 * megabyte),
                AppMemory(name: "OrbStack", bytes: 2000 * megabyte),
            ],
            containers: HostedContainers(host: "OrbStack", usage: [
                container("db", cpu: nil, megabytes: 300), container("web", cpu: 5, megabytes: 100),
            ])
        )
        #expect(rows == [
            AppMemory(name: "Safari", bytes: 900 * megabyte),
            AppMemory(name: "OrbStack VM", bytes: 1600 * megabyte, kind: .containerHost),
            AppMemory(name: "db", bytes: 300 * megabyte, kind: .container),
            AppMemory(name: "web", bytes: 100 * megabyte, kind: .container),
        ])
    }

    @Test("containers holding more than the host shows keep their own figures")
    func memoryIsNotScaled() {
        // Measured inside the VM, so it is the host's figure that is short.
        let rows = ContainerSplit.memory(
            [AppMemory(name: "OrbStack", bytes: 200 * megabyte)],
            containers: HostedContainers(host: "OrbStack", usage: [
                container("db", cpu: nil, megabytes: 300),
            ])
        )
        #expect(rows == [AppMemory(name: "db", bytes: 300 * megabyte, kind: .container)])
    }

    @Test("a container and an app can share a name without sharing a row")
    func rowsStayDistinct() {
        let rows = ContainerSplit.memory(
            [
                AppMemory(name: "redis", bytes: 50 * megabyte),
                AppMemory(name: "OrbStack", bytes: 2000 * megabyte),
            ],
            containers: HostedContainers(host: "OrbStack", usage: [
                container("redis", cpu: nil, megabytes: 7),
            ])
        )
        #expect(Set(rows.map(\.id)).count == rows.count)
    }

    @Test("the Docker list is busiest first, then largest, and capped")
    func dockerListRanking() {
        let ranked = ContainerSplit.ranked(
            [
                container("idle-small", cpu: 0, megabytes: 10),
                container("busy", cpu: 40, megabytes: 5),
                container("new", cpu: nil, megabytes: 500),
                container("idle-big", cpu: 0, megabytes: 200),
            ],
            topCount: 3
        )
        #expect(ranked.map(\.name) == ["busy", "new", "idle-big"])
    }
}

@Suite("Containers through the attributor")
struct ContainerAttributionTests {
    private let start = ContinuousClock.now

    @Test("a busy container earns a place in the top apps ahead of a quieter app")
    func containersCompeteForTheTopRows() {
        let attributor = AppPowerAttributor(machToSeconds: 1, ticksPerSecond: 1)
        let names: (pid_t) -> String = { [100: "OrbStack", 200: "Xcode", 300: "Safari"][$0] ?? "?" }
        let idle = ProcSample(ownTime: 0, childTime: 0, parent: 1)
        _ = attributor.attribute(
            procs: [100: idle, 200: idle, 300: idle], busyTicks: 0, now: start,
            processorCount: 8, budgetWatts: 8, topCount: 2, name: names
        )
        // Over 1s: OrbStack 5s (4s of it one container), Xcode 2s, Safari 1s.
        let apps = try! #require(attributor.attribute(
            procs: [
                100: ProcSample(ownTime: 5, childTime: 0, parent: 1),
                200: ProcSample(ownTime: 2, childTime: 0, parent: 1),
                300: ProcSample(ownTime: 1, childTime: 0, parent: 1),
            ],
            busyTicks: 8, now: start.advanced(by: .seconds(1)),
            processorCount: 8, budgetWatts: 8, topCount: 2, name: names,
            containers: HostedContainers(host: "OrbStack", usage: [
                ContainerUsage(id: "db", name: "db", cpuPercent: 400, memoryBytes: 0),
            ])
        ))
        #expect(apps.map(\.name) == ["db", "Xcode"])
        #expect(apps.map(\.watts) == [4, 2])
    }

    @Test("a large container earns a place in the top apps by memory")
    func containersCompeteForTheTopMemoryRows() {
        let attributor = AppPowerAttributor(machToSeconds: 1, ticksPerSecond: 1)
        let names: (pid_t) -> String = { [100: "OrbStack", 200: "Xcode"][$0] ?? "?" }
        let apps = attributor.memoryUsage(
            procs: [
                100: ProcSample(ownTime: 0, childTime: 0, parent: 1, footprintBytes: 1000 * megabyte),
                200: ProcSample(ownTime: 0, childTime: 0, parent: 1, footprintBytes: 300 * megabyte),
            ],
            topCount: 2, name: names,
            containers: HostedContainers(host: "OrbStack", usage: [
                ContainerUsage(id: "db", name: "db", cpuPercent: nil, memoryBytes: 600 * megabyte),
            ])
        )
        #expect(apps.map(\.name) == ["db", "OrbStack VM"])
    }
}
