import Foundation
import OpenCircuitKit

// DashboardExporter — after each ring sync, POST the user's HRV to their self-hosted
// "life-coach-dashboard" backend so the dashboard's HRV pipe no longer depends on a manual
// screenshot-OCR chore. HRV is the ONLY metric sent (a firewall decision): sleep / HR / SpO₂ /
// steps reach the dashboard through a different pipeline and must NOT be duplicated here. The
// server's own firewall is keyed on the `source` prefix — it ALLOWS only HRV / respiratory /
// body_temp from a "OpenCircuit…" source — so sending anything else would be rejected anyway.
//
// This is a deliberate sibling of `CalibrationSessionManager` (CalibrationSupport.swift): same
// `*Defaults` UserDefaults-keys enum, same computed `baseURL`/auth-from-UserDefaults, same
// `buildRequest` / `validate` / `URLSession.shared.data(for:)` shape. The ONLY networking
// differences are the auth header (`X-API-Key`, not the calibration token header) and the
// HAE-dialect JSON body.
//
// HRV representation — PER-EPOCH samples, sent as-is (NOT a per-night value):
//   The ring emits per-epoch RMSSD (ms) during sleep; `BulkSleep.samples` writes each one as a
//   `QuantitySample(kind: .hrvSDNN)` into `LocalStore` (the SDNN-typed field carries RMSSD — see
//   HRV.swift / HEALTHKIT_MAPPING.md). There is NO persisted per-night HRV value in the data model
//   (`StoredSleepSummary` stores a derived stress score, not an HRV average — the dashboard-style
//   nightly mean is only ever computed at display time, e.g. VitalsStatusCardView). Rather than
//   invent a new nightly aggregation, we send the raw per-epoch samples with their real device
//   timestamps and let the server average per calendar day (its documented behaviour). This keeps
//   the exporter a thin read-and-POST over the existing `LocalStore.recentSamples` query.
//
// Watermark: `dashboard.lastHRVExportEpoch` (a `timeIntervalSince1970` Double) records the newest
// HRV sample time already sent, so each sync only POSTs what's new. FIRST export (watermark unset)
// is capped to the last `firstRunLookbackDays` days so a fresh install doesn't spam the whole
// on-device history in one go (raw samples are pruned to 30 days anyway — see LocalStore).

enum DashboardDefaults {
    static let baseURLKey = "dashboard.baseURL"
    static let apiKeyKey = "dashboard.apiKey"
    static let enabledKey = "dashboard.enabled"
    /// Newest HRV sample time (timeIntervalSince1970) already exported. 0 / absent ⇒ never exported.
    static let lastHRVExportEpochKey = "dashboard.lastHRVExportEpoch"
    /// The user's Tailscale-reachable life-coach-dashboard backend.
    static let defaultBaseURL = "http://100.103.177.47:8000"
}

@MainActor
final class DashboardExporter {
    /// First-export lookback cap (days) so a fresh install doesn't POST the whole retained history.
    static let firstRunLookbackDays = 14

    /// Must start with "OpenCircuit" — the server firewall allows only HRV/respiratory/body_temp
    /// from this source prefix. Kept exact so a future rename here is a conscious, reviewed change.
    static let sourceName = "OpenCircuit"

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

    /// Read HRV samples newer than the watermark from the store, POST them as an HAE-dialect
    /// payload, and — only on a confirmed 2xx — advance the watermark to the newest sent sample.
    /// Returns a short human-readable status for the settings UI / observability breadcrumb.
    /// No-ops (without touching the network or the watermark) when disabled or unconfigured, so a
    /// failed run always backfills next sync rather than losing samples.
    func exportHRV(store: LocalStore) async -> String {
        guard isEnabled else { return "Dashboard sync off" }
        guard apiKey != nil else { return "Dashboard sync not configured (missing API key)" }

        let defaults = UserDefaults.standard
        let watermark = defaults.double(forKey: DashboardDefaults.lastHRVExportEpochKey)
        let now = Date()
        // First export (watermark unset): cap to the last N days. Otherwise resume from the
        // watermark. `recentSamples` returns `start >= since`, so strictly filter past the
        // watermark to avoid re-sending the boundary sample (harmless to the server's per-day
        // averaging, but cleaner). On a first run watermark == 0, so `> 0` keeps every real date.
        let since = watermark > 0
            ? Date(timeIntervalSince1970: watermark)
            : now.addingTimeInterval(-Double(Self.firstRunLookbackDays) * 86_400)

        let fresh: [QuantitySample]
        do {
            fresh = try store.recentSamples(kind: .hrvSDNN, since: since)
                .filter { $0.start.timeIntervalSince1970 > watermark }
        } catch {
            return "Dashboard sync couldn't read HRV: \(error.localizedDescription)"
        }
        guard !fresh.isEmpty else { return "Nothing new to send" }

        do {
            var request = try buildRequest(path: "/api/health/import/push",
                                           method: "POST",
                                           contentType: "application/json")
            // Bound the POST so a slow/unreachable backend can't eat the whole background budget.
            request.timeoutInterval = 20
            request.httpBody = try Self.payload(for: fresh)

            let (_, response) = try await URLSession.shared.data(for: request)
            try validate(response: response)

            // Success: advance the watermark past the newest sample actually sent.
            if let newest = fresh.map(\.start).max() {
                defaults.set(newest.timeIntervalSince1970, forKey: DashboardDefaults.lastHRVExportEpochKey)
            }
            return "Sent \(fresh.count) HRV point\(fresh.count == 1 ? "" : "s")"
        } catch let error as DashboardHTTPError {
            return "Dashboard rejected HRV (HTTP \(error.statusCode))"
        } catch {
            return "Dashboard sync failed: \(error.localizedDescription)"
        }
    }

    /// Build the HAE-dialect body:
    /// {"data":{"metrics":[{"name":"heart_rate_variability","units":"ms","data":[
    ///     {"date":"yyyy-MM-dd HH:mm:ss","qty":<Double>,"source":"OpenCircuit"}, ...]}]}}
    /// `qty` is RMSSD in ms straight from the stored `.hrvSDNN` value (see the file header note).
    static func payload(for samples: [QuantitySample]) throws -> Data {
        let points: [[String: Any]] = samples.map { s in
            [
                "date": wallClockFormatter.string(from: s.start),
                "qty": s.value,
                "source": sourceName,
            ]
        }
        let metric: [String: Any] = [
            "name": "heart_rate_variability",
            "units": "ms",
            "data": points,
        ]
        let body: [String: Any] = ["data": ["metrics": [metric]]]
        return try JSONSerialization.data(withJSONObject: body)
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
