import Foundation
import SwiftUI
import UIKit
import MetricKit
import os

/// Local diagnostics for unexpected exits and resource pressure.
/// Only operation names, counts, app/build metadata and system diagnostics
/// are recorded. Search text, video URLs, page contents and cookies are never logged.
final class AppDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = AppDiagnostics()
    static let didUpdate = Notification.Name("NOIRDiagnosticsDidUpdate")

    struct Event: Codable, Identifiable {
        let id: String
        let timestamp: Date
        let name: String
        let details: [String: String]
        let availableMemoryMB: Int?
    }

    struct Snapshot {
        let previousSessionUnclosed: Bool
        let previousLastEventName: String?
        let previousLastEventDate: Date?
        let previousAppState: String?
        let events: [Event]
        let metricPayloadCount: Int
        let diagnosticPayloadCount: Int
        let lastCrashReason: String?
        let lastCrashDate: Date?
        let availableMemoryMB: Int?
        let physicalMemoryMB: Int
        let logBytes: Int
        let memoryWarningCount: Int
        let networkRequests: Int
        let streamProbes: Int
        let activeNetworkRequests: Int
        let activeStreamProbes: Int
    }

    private let queue = DispatchQueue(label: "com.noir.app.diagnostics")
    private let defaults = UserDefaults.standard
    private var started = false
    private var previousSessionUnclosed = false
    private var previousLastEventName: String?
    private var previousLastEventDate: Date?
    private var previousAppState: String?
    private var lastRecordAt: [String: Date] = [:]
    private let maximumEventCount = 200
    private let maximumSystemPayloads = 8

    private let sessionOpenKey = "NOIRDiagnostics.sessionOpen"
    private let lastEventNameKey = "NOIRDiagnostics.lastEventName"
    private let lastEventDateKey = "NOIRDiagnostics.lastEventDate"
    private let appStateKey = "NOIRDiagnostics.lastAppState"
    private let lastCrashReasonKey = "NOIRDiagnostics.lastCrashReason"
    private let lastCrashDateKey = "NOIRDiagnostics.lastCrashDate"
    private let memoryWarningCountKey = "NOIRDiagnostics.memoryWarningCount"

    private override init() { super.init() }

    // MARK: Lifecycle

    func start() {
        let didStart = queue.sync { () -> Bool in
            guard !started else { return false }
            started = true
            previousSessionUnclosed = defaults.bool(forKey: sessionOpenKey)
            previousLastEventName = defaults.string(forKey: lastEventNameKey)
            previousLastEventDate = defaults.object(forKey: lastEventDateKey) as? Date
            previousAppState = defaults.string(forKey: appStateKey)
            prepareDirectory()
            defaults.set(true, forKey: sessionOpenKey)
            return true
        }
        guard didStart else { return }

        NotificationCenter.default.addObserver(
            self, selector: #selector(memoryWarningReceived),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)

        MXMetricManager.shared.add(self)

        let info = Bundle.main.infoDictionary ?? [:]
        record("App launched", details: [
            "appVersion": info["CFBundleShortVersionString"] as? String ?? "unknown",
            "build": info["CFBundleVersion"] as? String ?? "unknown",
            "device": UIDevice.current.model,
            "iOS": UIDevice.current.systemVersion,
            "physicalMemoryMB": "\(ProcessInfo.processInfo.physicalMemory / 1_048_576)",
            "previousAppState": previousAppState ?? "unknown"
        ])
    }

    @objc private func memoryWarningReceived() {
        queue.sync {
            defaults.set(defaults.integer(forKey: memoryWarningCountKey) + 1,
                         forKey: memoryWarningCountKey)
        }
        record("Memory warning received")
        // SearchEngine.handleMemoryWarning is invoked only from
        // AppDelegate.applicationDidReceiveMemoryWarning. This observer
        // fires for the same warning; calling the handler here as well
        // bumps the search generation twice.
    }

    func recordAppState(_ state: String) {
        record("App state changed", details: ["appState": state])
    }

    func markTerminationCallback() {
        record("Termination callback delivered", details: ["appState": "terminating"])
        queue.sync { defaults.set(false, forKey: sessionOpenKey) }
    }

    // MARK: Event journal

    func record(_ name: String, details: [String: String] = [:]) {
        let now = Date()
        // Keep diagnostics to small, known operational labels. Callers must not
        // pass search terms, URLs, titles, cookie values or arbitrary page data.
        let safeDetails = details.reduce(into: [String: String]()) { result, pair in
            result[String(pair.key.prefix(32))] = String(pair.value.prefix(96))
        }
        let memory = Self.availableMemoryMB()

        queue.sync {
            guard started else { return }
            let throttle: TimeInterval = name.hasPrefix("Thumbnail") ? 3 : 1
            if let last = lastRecordAt[name], now.timeIntervalSince(last) < throttle {
                return
            }
            lastRecordAt[name] = now
            let event = Event(
                id: UUID().uuidString,
                timestamp: now,
                name: String(name.prefix(80)),
                details: safeDetails,
                availableMemoryMB: memory)
            appendEventLocked(event)
            defaults.set(event.name, forKey: lastEventNameKey)
            defaults.set(now, forKey: lastEventDateKey)
            if let state = safeDetails["appState"] {
                defaults.set(state, forKey: appStateKey)
            }
        }

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        }
    }

    private func appendEventLocked(_ event: Event) {
        guard let directory = diagnosticsDirectory() else { return }
        let url = directory.appendingPathComponent("events.jsonl")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let encoded = try? encoder.encode(event),
              let line = String(data: encoded, encoding: .utf8) else { return }

        let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let retained = (previous + line + "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(maximumEventCount)
            .map(String.init)
            .joined(separator: "\n") + "\n"
        try? retained.write(to: url, atomically: true, encoding: .utf8)
    }

    private func readEventsLocked() -> [Event] {
        guard let directory = diagnosticsDirectory() else { return [] }
        let url = directory.appendingPathComponent("events.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return Array(text.split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(80)
            .compactMap { try? decoder.decode(Event.self, from: Data($0.utf8)) }
            .reversed())
    }

    // MARK: MetricKit

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics ?? []
            let hangs = payload.hangDiagnostics ?? []
            let cpu = payload.cpuExceptionDiagnostics ?? []
            let disk = payload.diskWriteExceptionDiagnostics ?? []
            persistSystemPayload(payload.jsonRepresentation(), prefix: "diagnostic")

            for crash in crashes {
                let reason = crash.terminationReason ?? "Not provided by iOS"
                queue.sync {
                    defaults.set(reason, forKey: lastCrashReasonKey)
                    defaults.set(payload.timeStampEnd, forKey: lastCrashDateKey)
                }
                record("MetricKit crash report", details: [
                    "terminationReason": reason,
                    "signal": "\(crash.signal?.intValue ?? 0)",
                    "exceptionType": "\(crash.exceptionType?.intValue ?? 0)",
                    "exceptionCode": "\(crash.exceptionCode?.intValue ?? 0)"
                ])
            }

            record("MetricKit diagnostic payload", details: [
                "crashes": "\(crashes.count)",
                "hangs": "\(hangs.count)",
                "cpuExceptions": "\(cpu.count)",
                "diskWriteExceptions": "\(disk.count)"
            ])
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            persistSystemPayload(payload.jsonRepresentation(), prefix: "metric")
            record("MetricKit performance payload", details: [
                "periodEnd": ISO8601DateFormatter().string(from: payload.timeStampEnd)
            ])
        }
    }

    private func persistSystemPayload(_ data: Data, prefix: String) {
        queue.sync {
            guard let directory = diagnosticsDirectory() else { return }
            let name = "\(prefix)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json"
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)

            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])) ?? []
            let systemFiles = files.filter {
                $0.lastPathComponent.hasPrefix("metric-")
                    || $0.lastPathComponent.hasPrefix("diagnostic-")
            }.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
            for old in systemFiles.prefix(max(0, systemFiles.count - maximumSystemPayloads)) {
                try? FileManager.default.removeItem(at: old)
            }
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        }
    }

    // MARK: Snapshot and export

    func snapshot() -> Snapshot {
        let memory = Self.availableMemoryMB()
        let networkRequests = NetStats.pageGets
        let streamProbes = NetStats.probes
        let activeNetworkRequests = NetStats.activePageGets
        let activeStreamProbes = NetStats.activeProbes
        return queue.sync {
            guard let directory = diagnosticsDirectory() else {
                return Snapshot(
                    previousSessionUnclosed: previousSessionUnclosed,
                    previousLastEventName: previousLastEventName,
                    previousLastEventDate: previousLastEventDate,
                    previousAppState: previousAppState,
                    events: readEventsLocked(),
                    metricPayloadCount: 0,
                    diagnosticPayloadCount: 0,
                    lastCrashReason: defaults.string(forKey: lastCrashReasonKey),
                    lastCrashDate: defaults.object(forKey: lastCrashDateKey) as? Date,
                    availableMemoryMB: memory,
                    physicalMemoryMB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576),
                    logBytes: 0,
                    memoryWarningCount: defaults.integer(forKey: memoryWarningCountKey),
                    networkRequests: networkRequests,
                    streamProbes: streamProbes,
                    activeNetworkRequests: activeNetworkRequests,
                    activeStreamProbes: activeStreamProbes)
            }
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
            let logURL = directory.appendingPathComponent("events.jsonl")
            return Snapshot(
                previousSessionUnclosed: previousSessionUnclosed,
                previousLastEventName: previousLastEventName,
                previousLastEventDate: previousLastEventDate,
                previousAppState: previousAppState,
                events: readEventsLocked(),
                metricPayloadCount: files.filter { $0.lastPathComponent.hasPrefix("metric-") }.count,
                diagnosticPayloadCount: files.filter { $0.lastPathComponent.hasPrefix("diagnostic-") }.count,
                lastCrashReason: defaults.string(forKey: lastCrashReasonKey),
                lastCrashDate: defaults.object(forKey: lastCrashDateKey) as? Date,
                availableMemoryMB: memory,
                physicalMemoryMB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576),
                logBytes: (try? Data(contentsOf: logURL).count) ?? 0,
                memoryWarningCount: defaults.integer(forKey: memoryWarningCountKey),
                networkRequests: networkRequests,
                streamProbes: streamProbes,
                activeNetworkRequests: activeNetworkRequests,
                activeStreamProbes: activeStreamProbes)
        }
    }

    func exportReport() -> URL? {
        queue.sync {
            let info = Bundle.main.infoDictionary ?? [:]
            var lines = [
                "NOIR Diagnostics",
                "Generated: \(ISO8601DateFormatter().string(from: Date()))",
                "App version: \(info["CFBundleShortVersionString"] as? String ?? "unknown")",
                "Build: \(info["CFBundleVersion"] as? String ?? "unknown")",
                "Device: \(UIDevice.current.model)",
                "iOS: \(UIDevice.current.systemVersion)",
                "Physical memory: \(ProcessInfo.processInfo.physicalMemory / 1_048_576) MB",
                "Previous session marker still open: \(previousSessionUnclosed)",
                "Previous app state: \(previousAppState ?? "unknown")",
                "Previous last event: \(previousLastEventName ?? "unknown")",
                "Last MetricKit crash reason: \(defaults.string(forKey: lastCrashReasonKey) ?? "none received")",
                "",
                "Event journal (search text and video URLs are not recorded):"
            ]

            if let directory = diagnosticsDirectory() {
                let logURL = directory.appendingPathComponent("events.jsonl")
                if let log = try? String(contentsOf: logURL, encoding: .utf8) {
                    lines.append(log)
                }
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles])) ?? []
                for file in files.filter({
                    $0.pathExtension == "json"
                        && ($0.lastPathComponent.hasPrefix("metric-")
                            || $0.lastPathComponent.hasPrefix("diagnostic-"))
                }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    if let text = try? String(contentsOf: file, encoding: .utf8) {
                        lines.append("\n--- \(file.lastPathComponent) ---\n")
                        lines.append(text)
                    }
                }
            }

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("NOIR-Diagnostics-\(UUID().uuidString.prefix(8)).txt")
            do {
                try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
                return url
            } catch {
                return nil
            }
        }
    }

    func clear() {
        queue.sync {
            guard let directory = diagnosticsDirectory() else { return }
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
            for file in files { try? FileManager.default.removeItem(at: file) }
            defaults.removeObject(forKey: lastEventNameKey)
            defaults.removeObject(forKey: lastEventDateKey)
            defaults.removeObject(forKey: lastCrashReasonKey)
            defaults.removeObject(forKey: lastCrashDateKey)
            defaults.set(0, forKey: memoryWarningCountKey)
            previousSessionUnclosed = false
            previousLastEventName = nil
            previousLastEventDate = nil
            previousAppState = nil
        }
        record("Diagnostics log cleared")
    }

    // MARK: Storage and memory

    private func prepareDirectory() {
        guard let directory = diagnosticsDirectory() else { return }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try? mutable.setResourceValues(values)
    }

    private func diagnosticsDirectory() -> URL? {
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = support.appendingPathComponent("NOIRDiagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func availableMemoryMB() -> Int? {
        let bytes = os_proc_available_memory()
        guard bytes > 0 else { return nil }
        return Int(bytes / 1_048_576)
    }
}

// MARK: - Diagnostics screen

private struct DiagnosticsShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot = AppDiagnostics.shared.snapshot()
    @State private var shareFile: DiagnosticsShareFile?
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    previousSessionCard
                    memoryCard
                    networkCard
                    metricKitCard
                    actions
                    eventJournal
                    privacyNote
                }
                .padding(.horizontal, Layout.margin)
                .padding(.top, 16)
                .padding(.bottom, 32)
            }
            .background(N.groupBg.ignoresSafeArea())
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }.foregroundColor(N.red)
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: AppDiagnostics.didUpdate)) { _ in
            refresh()
        }
        .sheet(item: $shareFile) { item in
            DiagnosticsActivitySheet(activityItems: [item.url])
        }
        .confirmationDialog("Clear diagnostic logs?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Clear Logs", role: .destructive) {
                AppDiagnostics.shared.clear()
                refresh()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var previousSessionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Previous session", systemImage: "exclamationmark.triangle")
                .font(N.label).foregroundColor(N.text)
            if snapshot.previousSessionUnclosed {
                Text("NOIR did not record a termination callback before this launch.")
                    .font(N.scaled(15, weight: .semibold)).foregroundColor(N.text)
                Text("iOS may suspend and later terminate an app without a final callback. This marker alone does not prove a crash or memory-related exit.")
                    .font(N.caption).foregroundColor(N.sub)
                if let state = snapshot.previousAppState { valueLine("Last app state", state) }
                if let name = snapshot.previousLastEventName { valueLine("Last saved event", name) }
                if let date = snapshot.previousLastEventDate {
                    valueLine("Last event time", date.formatted(date: .abbreviated, time: .standard))
                }
            } else {
                Text("No incomplete previous-session marker was found.")
                    .font(N.scaled(15, weight: .semibold)).foregroundColor(N.text)
                Text("This does not rule out an earlier system termination.")
                    .font(N.caption).foregroundColor(N.sub)
            }
            if let reason = snapshot.lastCrashReason {
                Rectangle().fill(N.line).frame(height: 0.5)
                valueLine("Latest MetricKit termination reason", reason)
                if let date = snapshot.lastCrashDate {
                    valueLine("MetricKit report date", date.formatted(date: .abbreviated, time: .standard))
                }
            }
        }
        .padding(14).background(N.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
            .strokeBorder(N.line, lineWidth: 0.5))
    }

    private var memoryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Memory", systemImage: "memorychip")
                .font(N.label).foregroundColor(N.text)
            HStack(alignment: .firstTextBaseline) {
                Text(snapshot.availableMemoryMB.map { "\($0) MB" } ?? "Unavailable")
                    .font(N.scaled(24, weight: .semibold)).foregroundColor(N.text)
                Spacer()
                Text("Available app memory")
                    .font(N.caption).foregroundColor(N.sub)
                    .multilineTextAlignment(.trailing)
            }
            valueLine("Physical device memory", "\(snapshot.physicalMemoryMB) MB")
            valueLine("Memory warnings this install", "\(snapshot.memoryWarningCount)")
            Text("Available memory is a live estimate, not a measurement of the app's exact memory footprint. A warning is evidence of pressure, not proof that it caused an exit.")
                .font(N.caption).foregroundColor(N.sub)
        }
        .padding(14).background(N.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
            .strokeBorder(N.line, lineWidth: 0.5))
    }

    private var networkCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Network activity", systemImage: "network")
                .font(N.label).foregroundColor(N.text)
            valueLine("Page, image and player requests issued", "\(snapshot.networkRequests)")
            valueLine("Stream probes issued", "\(snapshot.streamProbes)")
            valueLine("Requests active now", "\(snapshot.activeNetworkRequests)")
            valueLine("Stream probes active now", "\(snapshot.activeStreamProbes)")
            Text("Counts are since this app process launched. Failed requests are listed in Recent activity without their URLs.")
                .font(N.caption).foregroundColor(N.sub)
        }
        .padding(14).background(N.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
            .strokeBorder(N.line, lineWidth: 0.5))
    }

    private var metricKitCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Apple MetricKit", systemImage: "waveform.path.ecg")
                .font(N.label).foregroundColor(N.text)
            valueLine("Diagnostic payloads", "\(snapshot.diagnosticPayloadCount)")
            valueLine("Performance payloads", "\(snapshot.metricPayloadCount)")
            valueLine("Local event log", "\(snapshot.events.count) events · \(snapshot.logBytes) bytes")
            Text("System reports can arrive later. Keep the report with the matching app build when investigating an exit.")
                .font(N.caption).foregroundColor(N.sub)
        }
        .padding(14).background(N.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
            .strokeBorder(N.line, lineWidth: 0.5))
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                AppDiagnostics.shared.record("Diagnostics export requested")
                if let url = AppDiagnostics.shared.exportReport() {
                    shareFile = DiagnosticsShareFile(url: url)
                }
            } label: {
                Label("Export Report", systemImage: "square.and.arrow.up")
                    .font(N.scaled(15, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                    .foregroundColor(.white).background(N.red)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Button(role: .destructive) { confirmClear = true } label: {
                Image(systemName: "trash").font(N.scaled(16, weight: .semibold))
                    .frame(width: 48, height: 44).foregroundColor(N.red)
                    .background(N.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(N.line, lineWidth: 0.5))
            }
            .accessibilityLabel("Clear diagnostic logs")
        }
    }

    private var eventJournal: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recent activity").font(N.label).foregroundColor(N.text)
            if snapshot.events.isEmpty {
                Text("No diagnostic events recorded yet.")
                    .font(N.caption).foregroundColor(N.sub)
            } else {
                ForEach(snapshot.events) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(event.name).font(N.scaled(14, weight: .medium)).foregroundColor(N.text)
                            Spacer(minLength: 8)
                            Text(event.timestamp.formatted(date: .omitted, time: .standard))
                                .font(N.scaled(11)).foregroundColor(N.faint)
                        }
                        if !event.details.isEmpty {
                            Text(event.details.keys.sorted().map {
                                "\($0): \(event.details[$0] ?? "")"
                            }.joined(separator: " · "))
                            .font(N.scaled(11)).foregroundColor(N.sub)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        if let memory = event.availableMemoryMB {
                            Text("Available app memory: \(memory) MB")
                                .font(N.scaled(11)).foregroundColor(N.faint)
                        }
                    }
                    .padding(.vertical, 7)
                    if event.id != snapshot.events.last?.id {
                        Rectangle().fill(N.line).frame(height: 0.5)
                    }
                }
            }
        }
        .padding(14).background(N.surface)
        .clipShape(RoundedRectangle(cornerRadius: Radii.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
            .strokeBorder(N.line, lineWidth: 0.5))
    }

    private var privacyNote: some View {
        Text("Stored on this device. NOIR does not log search text, video URLs, page contents, cookies or browsing history. Export only when you choose to share a report.")
            .font(N.caption).foregroundColor(N.sub).padding(.horizontal, 4)
    }

    private func valueLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(N.caption).foregroundColor(N.sub)
            Spacer(minLength: 8)
            Text(value).font(N.scaled(13, weight: .medium))
                .foregroundColor(N.text).multilineTextAlignment(.trailing)
        }
    }

    private func refresh() { snapshot = AppDiagnostics.shared.snapshot() }
}

private struct DiagnosticsActivitySheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(
            activityItems: activityItems, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(
                x: controller.view.bounds.midX,
                y: controller.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
