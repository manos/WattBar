import Charts
import SwiftUI
import WattBarCore

struct PowerPanelView: View {
    /// What the Apps list is ranked by, and so which figures it shows; or,
    /// for Docker, the containers on their own with both figures.
    private enum AppMetric: String, CaseIterable {
        case cpu = "CPU"
        case ram = "RAM"
        case docker = "Docker"
    }

    @Bindable var monitor: PowerMonitor
    @AppStorage("appMetric") private var appMetric = AppMetric.cpu
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchAtLoginError: String?
    @State private var energyMode: EnergyMode?
    @State private var significantApps: [String]?
    @State private var didQueryApps = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if monitor.isAvailable {
                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.headlineIncludesCharging ? "System + Charging Power" : "System Power")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(monitor.statusText)
                        .font(.title)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if let average = monitor.averageWatts, let peak = monitor.peakWatts {
                        Text(String(format: "Last hour: avg %.1f W · peak %.1f W", average, peak))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    thermalLine
                    Text("Energy Mode: \(energyMode?.label ?? "Unavailable")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if monitor.chartPoints.count > 1 {
                    sparkline
                }

            } else {
                Label("Power sensors unavailable on this Mac", systemImage: "bolt.slash")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            significantEnergySection
            if monitor.isAvailable {
                componentSection
                appSection
                readingSection("Power Source", readings: monitor.sources)
            } else {
                Text("Energy Mode: \(energyMode?.label ?? "Unavailable")").font(.caption)
            }

            Divider()

            Picker("Update Every", selection: $monitor.updateInterval) {
                ForEach(PowerMonitor.intervalOptions, id: \.self) { interval in
                    Text(String(format: "%.0fs", interval))
                        .tag(interval)
                }
            }
            .font(.callout)

            Toggle("Decimals in Menu Bar", isOn: $monitor.showsMenuBarDecimals)
            Toggle("Show Battery Meter", isOn: $monitor.showsBatteryMeter)
            if monitor.showsBatteryMeter {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Compact View", isOn: $monitor.usesCompactView)
                        .help("Show watts inside the colored battery meter.")
                    if !monitor.usesCompactView {
                        Picker("Battery Position", selection: $monitor.batteryOnLeft) {
                            Text("Left").tag(true)
                            Text("Right").tag(false)
                        }
                        .pickerStyle(.segmented)
                        Toggle("Percentage Inside Battery", isOn: $monitor.showsBatteryPercentage)
                    }
                }
                .padding(.leading, 16)
            }
            Toggle("Include Charging Power", isOn: $monitor.includesChargingPower)
                .help("Adds the power flowing into the battery to the total, so it shows what the Mac is pulling rather than what it consumes.")

            launchAtLoginToggle

            Button("Quit WattBar") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(14)
        .frame(minWidth: 250, idealWidth: 280, alignment: .leading)
        .onAppear {
            // Resync: the login item can be changed in System Settings while
            // WattBar is running.
            launchAtLogin = LaunchAtLogin.isEnabled
        }
        .task {
            let source = NativeEnergyReport()
            // The OS already maintains a rolling report. Query immediately
            // on open and refresh while visible, not on every watt sample.
            while !Task.isCancelled {
                let mode = await source.mode()
                guard !Task.isCancelled else { return }
                energyMode = mode
                let names = await source.apps()
                guard !Task.isCancelled else { return }
                significantApps = names
                didQueryApps = true
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    private var significantEnergySection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Apps Using Significant Energy")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let names = significantApps, !names.isEmpty {
                ForEach(Array(names.enumerated()), id: \.offset) { _, name in
                    Text(verbatim: name)
                }
            } else {
                Text(significantApps != nil ? "No Apps Using Significant Energy" : didQueryApps ? "Unavailable" : "Checking…")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
    }

    private var launchAtLoginToggle: some View {
        Toggle("Launch at Login", isOn: $launchAtLogin)
            .onChange(of: launchAtLogin) { _, newValue in
                // Both the revert below and the onAppear resync write to
                // launchAtLogin, which re-fires this handler. Only act when
                // the new value disagrees with the system, so a write that
                // merely mirrors reality doesn't loop back into set().
                guard newValue != LaunchAtLogin.isEnabled else { return }
                do {
                    try LaunchAtLogin.set(enabled: newValue)
                } catch {
                    launchAtLoginError = error.localizedDescription
                    launchAtLogin = LaunchAtLogin.isEnabled
                }
            }
            .alert("Could not update login item", isPresented: .init(
                get: { launchAtLoginError != nil },
                set: { if !$0 { launchAtLoginError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text((launchAtLoginError ?? "") + """

                    If approval is required, allow WattBar in System Settings > \
                    General > Login Items.
                    """)
            }
    }

    private var sparkline: some View {
        Chart(monitor.chartPoints) { point in
            AreaMark(
                x: .value("Minutes Ago", point.minutesAgo),
                y: .value("Watts", point.watts)
            )
            .opacity(0.15)
            LineMark(
                x: .value("Minutes Ago", point.minutesAgo),
                y: .value("Watts", point.watts)
            )
            .lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartXScale(domain: -60...0)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .frame(height: 40)
        .accessibilityLabel("System power over the last hour")
    }

    private var thermalLine: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(thermalColor)
                .frame(width: 7, height: 7)
            Text("Thermal pressure: \(thermalLabel)")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var thermalLabel: String {
        switch monitor.thermalState {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }

    private var thermalColor: Color {
        switch monitor.thermalState {
        case .nominal: .green
        case .fair: .yellow
        case .serious: .orange
        case .critical: .red
        @unknown default: .gray
        }
    }

    private static let componentTotalHelp = """
    The rows below are averages over the update interval and add up to this \
    number, which is aligned to the energy counters' window and so can \
    differ a little from the figure at the top.

    A dimmed total means the sensors briefly disagreed, so WattBar is showing \
    the last set of rows that added up, alongside the total they add up to.
    """

    private static let staleTotalHelp = """
    The sensors briefly disagreed, so these are the last rows that added up, \
    shown against the total they add up to rather than the current one.
    """

    @ViewBuilder
    private var componentSection: some View {
        if let breakdown = monitor.componentBreakdown, !breakdown.readings.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Components")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    componentTotal(breakdown)
                }
                readingGrid(breakdown.readings)
            }
        }
    }

    /// Staleness dims the total, but dimming is the weakest of the three
    /// signals here: it also earns a symbol when colour and contrast are not
    /// to be relied on, and it is spoken as part of the accessibility value.
    private func componentTotal(_ breakdown: ComponentBreakdown) -> some View {
        HStack(spacing: 3) {
            if breakdown.isStale && differentiateWithoutColor {
                Image(systemName: "clock.badge.exclamationmark")
            }
            Text(String(format: "avg %.1f W", breakdown.totalWatts))
                .monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(breakdown.isStale ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
        .help(Self.componentTotalHelp)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Components total")
        .accessibilityValue(
            String(format: "average %.1f watts", breakdown.totalWatts)
                + (breakdown.isStale ? ", stale" : "")
        )
        .accessibilityHint(breakdown.isStale ? Self.staleTotalHelp : Self.componentTotalHelp)
    }

    @ViewBuilder
    private var appSection: some View {
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Apps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Rank Apps By", selection: shownMetric) {
                    ForEach(availableMetrics, id: \.self) { metric in
                        Text(metric.rawValue).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            switch shownMetric.wrappedValue {
            case .cpu: cpuAppList
            case .ram: memoryAppList
            case .docker: containerList
            }
        }
    }

    /// Docker is only on offer while an engine is answering: a tab that can
    /// never show anything is noise on a Mac without Docker.
    private var availableMetrics: [AppMetric] {
        AppMetric.allCases.filter { $0 != .docker || monitor.hasContainerEngine }
    }

    /// The remembered choice, falling back to CPU while Docker is the choice
    /// but its engine is not running.
    private var shownMetric: Binding<AppMetric> {
        Binding(
            get: { availableMetrics.contains(appMetric) ? appMetric : .cpu },
            set: { appMetric = $0 }
        )
    }

    /// Busiest first, with the watts that CPU share earns. Watts are split by
    /// CPU time, so the two columns always rank the same way.
    @ViewBuilder
    private var cpuAppList: some View {
        if !monitor.appReadings.isEmpty {
            readingGrid(monitor.appReadings, isAppList: true)
        } else if monitor.hasAppSample {
            appListPlaceholder("No measurable app activity")
        } else {
            appListPlaceholder("Measuring…")
        }
    }

    @ViewBuilder
    private var memoryAppList: some View {
        if let apps = monitor.appMemory, !apps.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(apps) { app in
                    GridRow {
                        rowLabel(app.name, help: Self.help(for: app.kind), kind: app.kind)
                        Text(Self.megabytesText(app.megabytes))
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .font(.callout)
        } else if monitor.appMemory != nil {
            appListPlaceholder("No readable app memory")
        } else {
            appListPlaceholder("Measuring…")
        }
    }

    /// Every container with both of its figures, since here there is no
    /// ranking to choose between.
    @ViewBuilder
    private var containerList: some View {
        if let containers = monitor.containers, !containers.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(containers) { container in
                    GridRow {
                        rowLabel(container.name, help: nil)
                        // No figure until there is an interval to measure.
                        Text(container.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "–")
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                        Text(Self.megabytesText(container.megabytes))
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                    }
                }
            }
            .font(.callout)
        } else if monitor.containers != nil {
            appListPlaceholder("No running containers")
        } else {
            appListPlaceholder("Measuring…")
        }
    }

    private static func megabytesText(_ megabytes: Double) -> String {
        megabytes.formatted(.number.precision(.fractionLength(0))) + " MB"
    }

    private static let containerHostHelp = """
    What is left of this app once its containers are listed on their own: \
    the virtual machine that runs them (its kernel and file caches) and the \
    app's own processes.
    """

    private static func help(for kind: AppKind) -> String? {
        kind == .containerHost ? containerHostHelp : nil
    }

    private func appListPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.tertiary)
    }

    @ViewBuilder
    private func readingSection(_ title: String, readings: [PowerMonitor.Reading]) -> some View {
        if !readings.isEmpty {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                readingGrid(readings)
            }
        }
    }

    private static let rowHelp: [String: String] = [
        "_other": """
        Power WattBar can't attribute to a specific app, so apps plus this \
        row add up to the system total:
        • The machine's fixed baseline: display backlight, SSD, radios, \
        speakers, and idle conversion losses.
        • GPU, Neural Engine, and Media Engine power, which have no \
        per-app counters.
        • CPU time from privileged system processes (Spotlight indexing, \
        WindowServer, security daemons), from processes that started and \
        exited between two updates, and from the kernel.
        """,
        "Display": """
        The SoC's display engines, which composite and drive the internal \
        and external screens. The panel's backlight has no readable power \
        counter and stays in Rest of System.
        """,
        "Media Engine": """
        Fixed-function media hardware: video encode/decode, the camera \
        image processor, and the media scaler.
        """,
        "Fabric & I/O": """
        The on-chip interconnect between SoC blocks, plus the PCIe links \
        to devices like the SSD and Wi-Fi. Covers the links only — the \
        devices themselves stay in Rest of System.
        """,
        "_rest": """
        Power with no readable counter: display backlight, SSD, \
        wifi/bluetooth, speakers, fans, and power-conversion losses. \
        Computed as the system total minus every component above.
        """,
        "PDTR": """
        Total power delivered by the power adapter. While the battery is \
        charging this includes the charge power, so it can be much higher \
        than system power.
        """,
        "PPBR": """
        Power drawn from the battery to run the system. While the battery \
        is charging, shows the power flowing into it instead.
        """,
    ]

    /// - Parameter isAppList: the detail is a figure in its own right (an
    ///   app's CPU use) rather than an annotation on the watts (a
    ///   temperature, "charging"), so it is set as prominently as they are;
    ///   and an app is listed for its CPU use, so a watt estimate too small
    ///   to show is left blank instead of reading 0.00 W.
    private func readingGrid(
        _ readings: [PowerMonitor.Reading], isAppList: Bool = false
    ) -> some View {
        let hasDetail = readings.contains { $0.detail != nil }
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(readings) { reading in
                GridRow {
                    rowLabel(
                        reading.label,
                        help: Self.rowHelp[reading.id] ?? Self.help(for: reading.kind),
                        kind: reading.kind
                    )
                    if hasDetail {
                        Text(reading.detail ?? "")
                            .font(isAppList ? .callout : .caption)
                            .foregroundStyle(isAppList ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                            .monospacedDigit()
                            .gridColumnAlignment(.trailing)
                    }
                    Text(
                        isAppList && reading.watts < PowerMath.minimumAppWatts
                            ? ""
                            : String(format: reading.watts < 0.095 ? "%.2f W" : "%.1f W", reading.watts)
                    )
                    .monospacedDigit()
                    .gridColumnAlignment(.trailing)
                }
            }
        }
        .font(.callout)
    }

    private func rowLabel(_ label: String, help: String?, kind: AppKind = .app) -> some View {
        HStack(spacing: 4) {
            if kind == .container {
                // Among apps, a container needs telling apart from one.
                Image(systemName: "shippingbox")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("Container")
            }
            Text(label)
                .foregroundStyle(.secondary)
                // One line keeps the grid tidy, but at accessibility sizes a
                // single line truncates most app names to nothing readable.
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .truncationMode(.tail)
            if let help {
                Image(systemName: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help(help)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
