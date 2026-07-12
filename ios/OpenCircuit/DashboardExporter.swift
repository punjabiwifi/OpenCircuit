import Foundation
import OpenCircuitKit

// DashboardExporter — after each ring sync, POST the RING's metrics to the user's self-hosted
// "life-coach-dashboard" backend so the app can become the sole source for the ring's data and the
// official RingConn app can be retired. This is a POST-ONLY mirror: it NEVER writes to HealthKit
// (that path is untouched) and it does NOT duplicate the steps pipeline.
//
// Metrics sent (each an HAE-dialect entry in `data.metrics[]`):
//   - Heart rate                → name "heart_rate",              units "count/min", qty = bpm
//   - Blood oxygen (SpO₂)       → name "blood_oxygen",            units "%",         qty = PERCENT 0–100
//   - Heart-rate variability    → name "heart_rate_variability",  units "ms",        qty = RMSSD ms
//   - Sleep (EXPERIMENTAL, own OFF-by-default toggle) → name "sleep_analysis", per-stage points.
//
// Resting HR is intentionally NOT sent: OpenCircuit has no stored resting-HR sample kind — it is
// DERIVED only at HealthKit-write time (HealthKitWriter.flushRestingHR → RestingHR.dailyValues,
// which needs HR samples + sleep). Re-deriving it here would be fragile, and daily resting HR
// already reaches the dashboard's HAE pipe by other means, so it is safely omitted.
//
// SpO₂ UNITS: the STORED `.spo2` QuantitySample.value is a 0…1 FRACTION (BulkSleep emits
// `Double(spo2)/100.0`; HealthKitWriter writes it with HKUnit.percent() as a fraction; Metrics.swift
// documents the unit as "fraction"). The server wants a 0–100 PERCENT, so we multiply by 100 here.
//
// The class is a deliberate sibling of `CalibrationSessionManager` (CalibrationSupport.swift): same
// `*Defaults` UserDefaults-keys enum, computed `baseURL`/auth-from-UserDefaults, and
// `buildRequest`/`validate`/`URLSession.shared.data(for:)` shape. Networking differences from the
// calibration path: the auth header is `X-API-Key` (not the calibration token header) and the body
// is the HAE metrics dialect.
//
// HRV/HR/SpO₂ representation — PER-EPOCH samples, sent as-is (no nightly aggregation). The ring
// emits per-epoch values that `BulkSleep.samples` persists as `QuantitySample`s in `LocalStore`;
// there is no persisted per-night value in the data model, so we send the raw per-epoch samples
// with their real device timestamps and let the server average per calendar day (its documented
// behaviour). This keeps the exporter a thin read-and-POST over `LocalStore.recentSamples`.
//
// Watermarks: PER-KIND (`dashboard.lastExportEpoch.<kind>`), so each metric backfills independently
// and a metric with nothing new never blocks another. Each records the newest sample time already
// sent and only advances on a confirmed 2xx. A missing key = first run for that kind, capped to the
// last `firstRunLookbackDays` days so a fresh install / a newly-enabled metric doesn't POST the
// whole retained history in one go (raw samples are pruned to 30 days anyway — see LocalStore).
//
// POST isolation: the three quantity vitals go in ONE POST (they are the validated cutover set);
// the EXPERIMENTAL sleep path is a SEPARATE POST behind its own toggle, so a sleep-side rejection
// during validation can never block the vitals that the household relies on.

enum DashboardDefaults {
    static let baseURLKey = "dashboard.baseURL"
    static let apiKeyKey = "dashboard.apiKey"
    static let enabledKey = "dashboard.enabled"
    /// Experimental sleep export — its own OFF-by-default gate so vitals can ship while sleep is
    /// still being validated against the official app before cutover.
    static let sendSleepKey = "dashboard.sendSleep"
    /// Per-kind watermark prefix. Full key = "dashboard.lastExportEpoch.<MetricKind.rawValue>"
    /// (e.g. ".heartRate", ".spo2", ".hrvSDNN", ".sleep"). Value = newest exported sample time as a
    /// `timeIntervalSince1970` Double. Absent ⇒ never exported (first run).
    static let exportEpochPrefix = "dashboard.lastExportEpoch."
    /// The user's Tailscale-reachable life-coach-dashboard backend.
    static let defaultBaseURL = "http://100.103.177.47:8000"

    static func exportEpochKey(_ kindRaw: String) -> String { exportEpochPrefix + kindRaw }
}

@MainActor
final class DashboardExporter {
    /// First-export lookback cap (days) per kind so a fresh install / newly-enabled metric doesn't
    /// POST the whole retained history.
    static let firstRunLookbackDays = 14

    /// Must start with "OpenCircuit" — the server firewall keys on this prefix to allow this app's
    /// permitted ring metrics (HR / resting-HR / SpO2 / HRV / respiratory / temp) and drop the rest
    /// (sleep until cutover, steps always). Kept exact so a rename here is a conscious, reviewed change.
    static let sourceName = "OpenCircuit"

    /// One exported quantity metric: which stored kind, how it names/units on the server, a short
    /// label for the status line, and the stored-value → server-qty transform.
    private struct QuantitySpec {
        let kind: MetricKind
        let name: String
        let units: String
        let label: String
        let transform: (Double) -> Double
    }

    /// The validated cutover vitals. SpO₂ is stored as a 0…1 fraction (see the file header) → ×100.
    private static let quantitySpecs: [QuantitySpec] = [
        QuantitySpec(kind: .heartRate, name: "heart_rate", units: "count/min", label: "HR", transform: { $0 }),
        QuantitySpec(kind: .spo2, name: "blood_oxygen", units: "%", label: "SpO₂", transform: { $0 * 100 }),
        QuantitySpec(kind: .hrvSDNN, name: "heart_rate_variability", units: "ms", label: "HRV", transform: { $0 }),
    ]

    /// Wall-clock formatter the server contract mandates: EXACTLY "yyyy-MM-dd HH:mm:ss" in LOCAL
    /// time (the server parses the first 19 chars with this format). `en_US_POSIX` pins the
    /// numbering/calendar so a non-Gregorian device locale can't reshape the string; the default
    /// (local) time zone is intentional — do NOT force UTC.
    static let wallClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private var baseURL: String {
        let value = UserDefaults.standard.string(forKey: DashboardDefaults.baseURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value! : DashboardDefaults.defaultBaseURL
    }

    private var apiKey: String? {
        let value = UserDefaults.standard.string(forKey: DashboardDefaults.apiKeyKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: DashboardDefaults.enabledKey)
    }

    private var sendSleep: Bool {
        UserDefaults.standard.bool(forKey: DashboardDefaults.sendSleepKey)
    }

    /// Read every enabled metric newer than its per-kind watermark, POST it (vitals in one POST,
    /// experimental sleep in a separate POST), and — only on a confirmed 2xx per POST — advance the
    /// watermarks for what was actually sent. Returns a short human-readable status for the settings
    /// UI / observability breadcrumb. No-ops (without touching the network or any watermark) when
    /// disabled or unconfigured, so a failed run always backfills next sync rather than losing data.
    func exportMetrics(store: LocalStore) async -> String {
        guard isEnabled else { return "Dashboard sync off" }
        guard apiKey != nil else { return "Dashboard sync not configured (missing API key)" }

        let now = Date()
        var sent: [String] = []
        var problems: [String] = []

        // ---- Validated vitals: HR + SpO₂ + HRV in ONE POST ----
        let vitals = await exportVitals(store: store, now: now)
        sent.append(contentsOf: vitals.sent)
        problems.append(contentsOf: vitals.problems)

        // ---- Sleep: SEPARATE POST, behind its own experimental toggle ----
        if sendSleep {
            let sleep = await exportSleep(store: store, now: now)
            sent.append(contentsOf: sleep.sent)
            problems.append(contentsOf: sleep.problems)
        }

        if sent.isEmpty {
            return problems.isEmpty ? "Nothing new to send" : problems.joined(separator: "; ")
        }
        var status = "Sent " + sent.joined(separator: ", ")
        if !problems.isEmpty { status += " (" + problems.joined(separator: "; ") + ")" }
        return status
    }

    // MARK: Vitals (HR / SpO₂ / HRV)

    private func exportVitals(store: LocalStore, now: Date) async -> (sent: [String], problems: [String]) {
        let defaults = UserDefaults.standard
        var metrics: [[String: Any]] = []
        var advances: [(key: String, epoch: Double)] = []
        var sent: [String] = []
        var problems: [String] = []

        for spec in Self.quantitySpecs {
            let key = DashboardDefaults.exportEpochKey(spec.kind.rawValue)
            let watermark = defaults.double(forKey: key)
            let since = watermark > 0
                ? Date(timeIntervalSince1970: watermark)
                : now.addingTimeInterval(-Double(Self.firstRunLookbackDays) * 86_400)
            let fresh: [QuantitySample]
            do {
                // `recentSamples` returns `start >= since` and `value > 0`; strictly filter past the
                // watermark to avoid re-sending the boundary sample. On a first run watermark == 0,
                // so `> 0` keeps every real date.
                fresh = try store.recentSamples(kind: spec.kind, since: since)
                    .filter { $0.start.timeIntervalSince1970 > watermark }
            } catch {
                problems.append("\(spec.label) read failed")
                continue
            }
            guard !fresh.isEmpty else { continue }
            metrics.append(Self.quantityMetric(spec: spec, samples: fresh))
            if let newest = fresh.map(\.start).max() {
                advances.append((key, newest.timeIntervalSince1970))
            }
            sent.append("\(fresh.count) \(spec.label)")
        }

        guard !metrics.isEmpty else { return (sent, problems) }
        do {
            try await post(metrics: metrics)
            for a in advances { defaults.set(a.epoch, forKey: a.key) }   // advance only on 2xx
            return (sent, problems)
        } catch let error as DashboardHTTPError {
            return ([], problems + ["vitals rejected (HTTP \(error.statusCode))"])
        } catch {
            return ([], problems + ["vitals failed: \(error.localizedDescription)"])
        }
    }

    private static func quantityMetric(spec: QuantitySpec, samples: [QuantitySample]) -> [String: Any] {
        let points: [[String: Any]] = samples.map { s in
            [
                "date": wallClockFormatter.string(from: s.start),
                "qty": spec.transform(s.value),
                "source": sourceName,
            ]
        }
        return ["name": spec.name, "units": spec.units, "data": points]
    }

    // MARK: Sleep (experimental)

    private func exportSleep(store: LocalStore, now: Date) async -> (sent: [String], problems: [String]) {
        let defaults = UserDefaults.standard
        let key = DashboardDefaults.exportEpochKey(MetricKind.sleep.rawValue)
        let watermark = defaults.double(forKey: key)
        let floor = watermark > 0
            ? Date(timeIntervalSince1970: watermark)
            : now.addingTimeInterval(-Double(Self.firstRunLookbackDays) * 86_400)

        let summaries: [StoredSleepSummary]
        do {
            // `sleepSummaries` predicates on the `night` (start-of-day) bucket; widen the low bound to
            // that day so a night whose window crosses the floor isn't missed, then gate precisely on
            // the window END below. Upper bound comfortably past today.
            summaries = try store.sleepSummaries(from: Calendar.current.startOfDay(for: floor),
                                                 to: now.addingTimeInterval(2 * 86_400))
        } catch {
            return ([], ["sleep read failed"])
        }
        // Only nights with a real window whose END is newer than the watermark.
        let fresh = summaries.filter {
            $0.inBedEnd > $0.inBedStart && $0.inBedEnd.timeIntervalSince1970 > watermark
        }
        let points = fresh.flatMap { Self.sleepPoints(for: $0) }
        guard !points.isEmpty else { return ([], []) }

        // HAE `sleep_analysis` carries no top-level units (qty is hours per point).
        let metric: [String: Any] = ["name": "sleep_analysis", "data": points]
        do {
            try await post(metrics: [metric])
            if let newest = fresh.map(\.inBedEnd).max() {
                defaults.set(newest.timeIntervalSince1970, forKey: key)   // advance only on 2xx
            }
            return (["\(fresh.count) sleep night\(fresh.count == 1 ? "" : "s")"], [])
        } catch let error as DashboardHTTPError {
            return ([], ["sleep rejected (HTTP \(error.statusCode))"])
        } catch {
            return ([], ["sleep failed: \(error.localizedDescription)"])
        }
    }

    /// Reconstruct coarse HAE `sleep_analysis` points from one stored nightly summary.
    ///
    /// OpenCircuit's staging is a LOCAL ESTIMATE — the ring never transmits stage labels
    /// (PROTOCOL.md §5.3), so the app infers them on-device. Per-epoch stage intervals are NOT
    /// persisted either (only per-stage MINUTE totals plus the night window), so per-stage DURATIONS
    /// (the `qty` hours) are accurate, but the intra-night PLACEMENT of the Deep/Core/REM/Awake
    /// blocks is reconstructed by laying them end-to-end from the real sleep onset — an
    /// approximation that is fine for the experimental, validate-before-cutover sleep path. "In Bed"
    /// uses the real recorded window. The server maps Core→light.
    private static func sleepPoints(for s: StoredSleepSummary) -> [[String: Any]] {
        var points: [[String: Any]] = []
        // The one interval we actually recorded.
        points.append(sleepPoint(stage: "In Bed", start: s.inBedStart, end: s.inBedEnd))
        // Per-stage blocks sequenced from the real onset (fallback: in-bed start).
        var cursor = s.sleepOnset > Date.distantPast ? s.sleepOnset : s.inBedStart
        let stageMinutes: [(String, Int)] = [
            ("Deep", s.deepMin), ("Core", s.lightMin), ("REM", s.remMin), ("Awake", s.awakeMin),
        ]
        for (stage, minutes) in stageMinutes where minutes > 0 {
            let end = cursor.addingTimeInterval(TimeInterval(minutes) * 60)
            points.append(sleepPoint(stage: stage, start: cursor, end: end))
            cursor = end
        }
        return points
    }

    private static func sleepPoint(stage: String, start: Date, end: Date) -> [String: Any] {
        [
            "value": stage,
            "qty": max(end.timeIntervalSince(start), 0) / 3600.0,   // hours
            "startDate": wallClockFormatter.string(from: start),
            "endDate": wallClockFormatter.string(from: end),
            "source": sourceName,
        ]
    }

    // MARK: Networking (sibling of CalibrationSessionManager)

    private func post(metrics: [[String: Any]]) async throws {
        var request = try buildRequest(path: "/api/health/import/push",
                                       method: "POST",
                                       contentType: "application/json")
        // Bound the POST so a slow/unreachable backend can't eat the whole background budget.
        request.timeoutInterval = 20
        let body: [String: Any] = ["data": ["metrics": metrics]]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (_, response) = try await URLSession.shared.data(for: request)
        try validate(response: response)
    }

    private func buildRequest(path: String, method: String = "POST", contentType: String? = nil) throws -> URLRequest {
        guard var components = URLComponents(string: baseURL) else { throw URLError(.badURL) }
        components.path = path
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let apiKey { request.setValue(apiKey, forHTTPHeaderField: "X-API-Key") }
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        return request
    }

    private func validate(response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard (200...299).contains(http.statusCode) else {
            throw DashboardHTTPError(statusCode: http.statusCode)
        }
    }
}

private struct DashboardHTTPError: Error {
    let statusCode: Int
}
