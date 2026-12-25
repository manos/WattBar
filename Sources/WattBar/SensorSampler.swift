import Foundation
import WattBarCore

/// One complete reading of the machine, as a value that can cross actor
/// boundaries. `systemWatts`, `chargeWatts`, and `sources` are means of the
/// readings taken over the update interval, so they describe the same
/// stretch of time and roughly add up; at a 1-second interval that is a
/// single "right now" reading. Everything derived from the component
/// counters uses `intervalSystemWatts` instead, which is aligned to exactly
/// the window those counters average over.
struct PowerSnapshot: Sendable {
    let systemWatts: Double?
    let intervalSystemWatts: Double?
    let isAvailable: Bool
    /// Power flowing into the battery; zero unless charging. Not part of
    /// `systemWatts`, which is what the machine itself consumes.
    let chargeWatts: Double
    let batteryPercent: Int?
    let sources: [PowerReading]
    /// nil when the energy counters had no interval to average over yet, in
    /// which case the caller keeps its previous breakdown.
    let components: ComponentBreakdown?
    /// nil when apps were not sampled, or when there was no interval to
    /// compare against yet.
    let apps: [AppPower]?
    /// nil when apps were not sampled. Needs no interval, so it is there on
    /// the first sweep even when `apps` is not.
    let appMemory: [AppMemory]?
    /// The running containers. nil when apps were not sampled, or when no
    /// Docker engine answered.
    let containers: [ContainerUsage]?
}

/// Owns every hardware handle and does all the blocking work: SMC ioctls,
/// IOKit battery reads, IOReport sampling, and the all-process sweep. Callers
/// get back a value snapshot, so nothing that touches hardware ever runs on
/// the main actor.
actor SensorSampler {
    /// SMC power channels. PSTR is the headline number: total system power,
    /// matching mactop's "Total System Power".
    private static let sourceChannels: [(key: String, label: String)] = [
        ("PDTR", "Power Adapter"),
        ("PPBR", "Battery"),
    ]

    private static let historyWindow: Duration = .seconds(3600)

    /// Every hardware handle, constructed together on first use. Opening the
    /// SMC and IOKit services and scanning every SMC key for temperature
    /// sensors costs the better part of a second, and an actor's initializer
    /// runs on whichever thread created it, which for PowerMonitor is the main
    /// one. Building them here instead keeps that cost on the actor's executor.
    private struct Resources {
        let smc: SMC?
        let battery: BatteryInfo?
        let energy: EnergyModel?
        let temperatures: TemperatureSensors?
        let appSampler = AppPowerSampler()
        let containerSampler = ContainerSampler()

        init() {
            let smc = SMC()
            self.smc = smc
            battery = BatteryInfo()
            energy = EnergyModel()
            temperatures = smc.map(TemperatureSensors.init)
        }
    }

    private var resources: Resources?

    /// SMC and battery readings taken since the last snapshot. Each channel
    /// fluctuates second to second and the SMC filters each on its own
    /// schedule, so single readings of two channels can disagree by several
    /// watts; their means over the interval agree.
    private struct ChannelReadings {
        var system: [Double] = []
        var sources: [String: [Double]] = [:]
        var charge: [Double] = []
        var isCharging = false
    }

    private var pending = ChannelReadings()

    /// Last system-total reading of the previous interval, for interval
    /// alignment.
    private var previousSystemWatts: Double?
    /// Last breakdown produced, so the app budget survives a refresh where
    /// the energy counters had nothing new to report.
    private var lastComponents: [PowerReading] = []
    /// The coherence state machine: decides whether this interval's rows can
    /// be published or the last coherent set should be republished.
    private var reconciler = ComponentReconciler()
    /// Rest of System residuals over the last hour, used to estimate the
    /// fixed part of that residual (backlight, SSD, radios) as a floor.
    private var restHistory: [PowerSample] = []
    /// Whether the previous snapshot swept processes. When app sampling
    /// resumes after a gap it rebaselines, rather than averaging its first
    /// estimate over however long it was paused.
    private var sampledAppsLastSnapshot = false

    init() {}

    /// Cheap after the first call: the handles are opened once and kept.
    private func loadResources() -> Resources {
        if let resources { return resources }
        let created = Resources()
        resources = created
        return created
    }

    /// Reads the SMC power channels and the battery gauge into the current
    /// interval's readings. A handful of ioctls, so cheap enough to call
    /// every second between snapshots.
    func sampleChannels() {
        let resources = loadResources()
        if let watts = resources.smc?.readValue(key: "PSTR") {
            pending.system.append(watts)
        }
        for channel in Self.sourceChannels {
            if let watts = resources.smc?.readValue(key: channel.key) {
                pending.sources[channel.key, default: []].append(watts)
            }
        }
        if let state = resources.battery?.read() {
            pending.charge.append(state.chargeWatts)
            pending.isCharging = state.isCharging
        }
    }

    func snapshot(includeApps: Bool, topCount: Int) -> PowerSnapshot {
        let resources = loadResources()
        sampleChannels()
        let readings = pending
        pending = ChannelReadings()

        let systemWatts = PowerMath.mean(readings.system)
        let intervalSystemWatts = PowerMath.intervalAverage(
            readings: readings.system, previous: previousSystemWatts
        )
        previousSystemWatts = readings.system.last ?? previousSystemWatts

        var components: ComponentBreakdown?
        if let samples = resources.energy?.sample() {
            let breakdown = componentReadings(
                from: samples,
                intervalSystemWatts: intervalSystemWatts,
                temperatures: resources.temperatures
            )
            components = breakdown
            if let breakdown {
                lastComponents = breakdown.readings
            }
        }

        var apps: AppUsage?
        var containers: HostedContainers?
        if includeApps {
            if !sampledAppsLastSnapshot {
                resources.appSampler.reset()
                resources.containerSampler.reset()
            }
            containers = resources.containerSampler.sample()
            let budget = PowerMath.attributableBudget(
                components: lastComponents,
                restFloor: PowerMath.restFloor(restHistory.map(\.watts)),
                intervalSystemWatts: intervalSystemWatts
            )
            apps = resources.appSampler.sample(
                budgetWatts: budget, topCount: topCount, containers: containers
            )
        }
        sampledAppsLastSnapshot = includeApps

        let chargeWatts = PowerMath.mean(readings.charge) ?? 0
        return PowerSnapshot(
            systemWatts: systemWatts,
            intervalSystemWatts: intervalSystemWatts,
            isAvailable: systemWatts != nil,
            chargeWatts: chargeWatts,
            batteryPercent: SystemBatteryMenu.chargePercent(),
            sources: sources(from: readings, chargeWatts: chargeWatts),
            components: components,
            apps: apps?.power,
            appMemory: apps?.memory,
            containers: containers?.usage
        )
    }

    /// Discards app-sampling history and takes a fresh baseline sweep, so the
    /// next snapshot has an interval to compare against rather than an average
    /// over however long sampling was paused.
    func resetAppBaseline(topCount: Int) {
        let resources = loadResources()
        resources.appSampler.reset()
        _ = resources.appSampler.sample(budgetWatts: nil, topCount: topCount)
        resources.containerSampler.reset()
        _ = resources.containerSampler.sample()
        sampledAppsLastSnapshot = true
    }

    private func sources(from readings: ChannelReadings, chargeWatts: Double) -> [PowerReading] {
        var sources = Self.sourceChannels.compactMap { channel in
            PowerMath.mean(readings.sources[channel.key] ?? []).map {
                PowerReading(id: channel.key, label: channel.label, watts: $0)
            }
        }

        // While charging, PPBR (power drawn from the battery) reads near
        // zero, leaving the adapter's extra output unexplained. Show the
        // charge inflow instead, flagged so the panel can annotate it.
        if readings.isCharging,
           let index = sources.firstIndex(where: { $0.id == "PPBR" }) {
            sources[index] = PowerReading(
                id: "PPBR",
                label: "Battery",
                watts: chargeWatts,
                detail: "charging"
            )
        }
        return sources
    }

    private func componentReadings(
        from samples: [ComponentSample],
        intervalSystemWatts: Double?,
        temperatures: TemperatureSensors?
    ) -> ComponentBreakdown? {
        let watts = PowerMath.bucketComponents(samples)
        let cpuTemp = temperatures?.cpuCelsius
        let gpuTemp = temperatures?.gpuCelsius
        let readings = PowerMath.componentOrder.compactMap { label in
            watts[label].map { value in
                let temp = switch label {
                case "CPU": cpuTemp
                case "GPU": gpuTemp
                default: Double?.none
                }
                return PowerReading(
                    id: label,
                    label: label,
                    watts: value,
                    detail: temp.map { String(format: "%.0f°C", $0) }
                )
            }
        }

        let outcome = reconciler.reconcile(
            readings: readings, intervalSystemWatts: intervalSystemWatts
        )
        if let rest = outcome.coherentRest {
            recordRest(rest)
        }
        return outcome.breakdown
    }

    private func recordRest(_ watts: Double) {
        let now = ContinuousClock.now
        restHistory.append(PowerSample(time: now, watts: watts))
        PowerMath.trim(&restHistory, before: now - Self.historyWindow)
    }
}
