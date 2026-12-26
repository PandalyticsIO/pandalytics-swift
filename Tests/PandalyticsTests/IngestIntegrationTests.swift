import Testing
import Foundation
@testable import Pandalytics

/// Integration test that sends real signals through the Pandalytics ingestion
/// endpoint to a dev environment.
///
/// Simulates a session (app_open → screen_view → screen_view → button_tap → app_close)
/// and verifies the endpoint accepts them (2xx) — which implies the ingestion
/// key was valid and the batch was accepted for the resolved app.
///
/// Required env vars (no fallback — the test skips if missing, because
/// without a valid key everything is forged):
///   PANDALYTICS_APP_ID         — UUID of the app you created in the dashboard
///   PANDALYTICS_INGESTION_KEY  — the `panda_pk_...` secret shown once at creation
///
/// Optional:
///   PANDALYTICS_INGEST_URL     — override the ingest URL
///                                (default: http://localhost:3000/api/v1/ingest
///                                 so the test hits a local dev server).
///
/// To run:
///   cd sdks/swift && \
///   PANDALYTICS_APP_ID=<uuid> PANDALYTICS_INGESTION_KEY=panda_pk_... \
///   swift test --filter IngestIntegration
///
/// On success the signals are accepted for ingestion within ~seconds.
@Suite("Ingest Integration")
struct IngestIntegrationTests {

    @Test("Simulated session is delivered via the ingest endpoint")
    func sessionDeliveredViaEndpoint() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let appId = env["PANDALYTICS_APP_ID"],
              let ingestionKey = env["PANDALYTICS_INGESTION_KEY"] else {
            // Skip cleanly rather than fail — running this test without real
            // creds is pointless since the endpoint would reject them.
            print("[integration-test] Skipping: PANDALYTICS_APP_ID and PANDALYTICS_INGESTION_KEY must be set.")
            return
        }

        let ingestURL = URL(
            string: env["PANDALYTICS_INGEST_URL"] ?? "http://localhost:3000/api/v1/ingest"
        )!

        let transport = PandalyticsTransport(
            ingestURL: ingestURL,
            ingestionKey: ingestionKey,
            options: .init(environment: .debug)
        )

        let installationHash = "test-installation-\(UUID().uuidString.prefix(8))"
        let now = ISO8601DateFormatter().string(from: Date())

        func makeSignal(type: String, screen: String? = nil, extraMeta: [String: String] = [:]) -> Signal {
            var meta = ["color_scheme": "dark", "source": "swift-integration-test"]
            for (k, v) in extraMeta { meta[k] = v }
            return Signal(
                signalType: type,
                timestamp: now,
                screenName: screen,
                appVersion: "1.0.0",
                buildNumber: "1",
                osName: "iOS",
                osVersion: "18.0",
                deviceModel: "iPhone15,2",
                deviceType: "phone",
                locale: "en_US",
                language: "en",
                region: "America/New_York",
                countryCode: "US",
                installationHash: String(installationHash),
                metadata: meta
            )
        }

        let signals: [Signal] = [
            makeSignal(type: "app_open"),
            makeSignal(type: "screen_view", screen: "HomeScreen"),
            makeSignal(type: "screen_view", screen: "SettingsScreen"),
            makeSignal(type: "button_tap", extraMeta: ["button_id": "save"]),
            makeSignal(type: "app_close"),
        ]

        let batch = SignalBatch(appId: appId, signals: signals)
        let result = await transport.send(batch: batch)

        #expect(
            result == .success,
            "Expected success but got \(result). Check that the ingest URL is reachable and the ingestion key is valid."
        )
    }

    /// Sends one installation's configuration the way `trackConfig` does — a
    /// `config_change` line carrying `config` — after an `app_open` backdated
    /// by `PANDALYTICS_CONFIG_DAYS_AGO` days (default 0), so a retention read
    /// by configuration has something old enough to count (#186).
    ///
    ///   PANDALYTICS_CONFIG_KEY    — default `e2e_config`
    ///   PANDALYTICS_CONFIG_VALUE  — default `swift`
    ///   PANDALYTICS_ENVIRONMENT   — default `debug`
    @Test("Installation config is delivered via the ingest endpoint")
    func configDeliveredViaEndpoint() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let appId = env["PANDALYTICS_APP_ID"],
              let ingestionKey = env["PANDALYTICS_INGESTION_KEY"] else {
            print("[integration-test] Skipping: PANDALYTICS_APP_ID and PANDALYTICS_INGESTION_KEY must be set.")
            return
        }
        let ingestURL = URL(
            string: env["PANDALYTICS_INGEST_URL"] ?? "http://localhost:3000/api/v1/ingest"
        )!
        let transport = PandalyticsTransport(
            ingestURL: ingestURL,
            ingestionKey: ingestionKey,
            options: .init(
                environment: PandalyticsEnvironment(rawValue: env["PANDALYTICS_ENVIRONMENT"] ?? "debug") ?? .debug
            )
        )

        let key = env["PANDALYTICS_CONFIG_KEY"] ?? "e2e_config"
        let value = env["PANDALYTICS_CONFIG_VALUE"] ?? "swift"
        let daysAgo = Double(env["PANDALYTICS_CONFIG_DAYS_AGO"] ?? "0") ?? 0
        let installationHash = "swift-e2e-\(UUID().uuidString.prefix(8))"
        let iso = ISO8601DateFormatter()
        let opened = iso.string(from: Date().addingTimeInterval(-daysAgo * 86_400))
        let now = iso.string(from: Date())

        func line(_ type: String, at timestamp: String) -> Signal {
            Signal(
                signalType: type, timestamp: timestamp, screenName: nil,
                appVersion: "1.0.0", buildNumber: "1",
                osName: "iOS", osVersion: "18.0",
                deviceModel: "iPhone15,2", deviceType: "phone",
                locale: "en_US", language: "en", region: "UTC", countryCode: "US",
                installationHash: installationHash,
                metadata: ["source": "swift-integration-test"]
            )
        }
        var change = line("config_change", at: now)
        change.config = [key: value]

        let result = await transport.send(
            batch: SignalBatch(appId: appId, signals: [line("app_open", at: opened), change])
        )
        print("[integration-test] config \(key)=\(value) for \(installationHash): \(result)")
        #expect(result == .success, "Expected success but got \(result).")
    }

    @Test("Forged ingestion key is rejected by the endpoint")
    func forgedKeyRejected() async throws {
        let env = ProcessInfo.processInfo.environment
        // This test runs unconditionally against localhost — no real creds needed.
        let ingestURL = URL(
            string: env["PANDALYTICS_INGEST_URL"] ?? "http://localhost:3000/api/v1/ingest"
        )!

        // Skip if there's no dev server — we check with a quick HEAD probe.
        // (The transport has a 10s timeout; a wrong URL would just fail slowly.)
        let transport = PandalyticsTransport(
            ingestURL: ingestURL,
            ingestionKey: "panda_pk_obviously-not-a-real-key",
            options: .init(environment: .debug)
        )

        let signal = Signal(
            signalType: "forgery_attempt",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            screenName: nil,
            appVersion: "1.0.0", buildNumber: "1",
            osName: "iOS", osVersion: "18.0",
            deviceModel: "iPhone15,2", deviceType: "phone",
            locale: "en_US", language: "en", region: "UTC",
            countryCode: "US",
            installationHash: "fake",
            metadata: nil
        )
        let batch = SignalBatch(appId: "00000000-0000-0000-0000-000000000000", signals: [signal])

        let result = await transport.send(batch: batch)

        // A wrong key maps to 401, which our transport translates to `.rejected`
        // (signals dropped, the buffer goes quiet). A `.networkError` means the dev server
        // isn't running; skip in that case rather than fail the whole suite.
        if result == .networkError {
            print("[integration-test] Skipping forgery test: dev server at \(ingestURL) is unreachable.")
            return
        }
        #expect(
            result == .rejected,
            "Expected forged key to be rejected (mapped to .rejected), got \(result)"
        )
    }
}
