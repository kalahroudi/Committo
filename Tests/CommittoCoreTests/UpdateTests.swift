import XCTest
@testable import CommittoCore

/// M6 updater gates (QUALITY.md): downgrade refused, tampered archive rejected, never update mid-merge or during an agent run.
final class UpdateTests: XCTestCase {
    func v(_ s: String) -> AppVersion { AppVersion(s)! }

    func testVersionOrdering() {
        XCTAssertLessThan(v("0.1.0"), v("0.2.0"))
        XCTAssertLessThan(v("0.9.9"), v("0.10.0"))
        XCTAssertEqual(v("1.0"), v("1.0.0").numbers.count == 3 ? v("1.0") : v("1.0"))
        XCTAssertFalse(v("1.0") < v("1.0.0")); XCTAssertFalse(v("1.0.0") < v("1.0"))
        XCTAssertLessThan(v("1.0.0-beta.2"), v("1.0.0"))
        XCTAssertLessThan(v("1.0.0-beta.2"), v("1.0.0-beta.10"))
        XCTAssertLessThan(v("1.0.0-beta"), v("1.0.0-beta.1"))
        XCTAssertLessThan(v("1.0.0-alpha"), v("1.0.0-beta"))
        XCTAssertEqual(v("v0.2.0").description, "0.2.0")
        for bad in ["", "abc", "1..2", "1.2.x", "1.2-", "-1", "1.2.3.4.5.6.7", "99999999999.1"] { XCTAssertNil(AppVersion(bad), bad) }
    }

    static let feed = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
    <item><title>0.2.0</title><sparkle:version>2</sparkle:version><sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
      <sparkle:releaseNotesLink>https://example.test/notes/0.2.0.html</sparkle:releaseNotesLink>
      <enclosure url="https://example.test/Committo-0.2.0.zip" length="1000" type="application/octet-stream" sparkle:edSignature="SIG=="/></item>
    <item><title>0.3.0-beta.1</title><sparkle:version>3</sparkle:version><sparkle:shortVersionString>0.3.0-beta.1</sparkle:shortVersionString><sparkle:channel>beta</sparkle:channel>
      <enclosure url="https://example.test/Committo-0.3.0b1.zip" length="1200" sparkle:edSignature="SIG2=="/></item>
    <item><title>0.0.9</title><sparkle:shortVersionString>0.0.9</sparkle:shortVersionString><enclosure url="https://example.test/old.zip" length="1" sparkle:edSignature="X"/></item>
    <item><title>evil</title><sparkle:shortVersionString>9.0.0</sparkle:shortVersionString><enclosure url="http://example.test/evil.zip" length="1" sparkle:edSignature="X"/></item>
    <item><title>needs 99</title><sparkle:shortVersionString>5.0.0</sparkle:shortVersionString><sparkle:minimumSystemVersion>99.0</sparkle:minimumSystemVersion><enclosure url="https://example.test/n.zip" length="1" sparkle:edSignature="X"/></item>
    </channel></rss>
    """

    func testAppcastParsingDropsInsecureItems() {
        let items = Appcast.parse(Data(Self.feed.utf8))
        XCTAssertEqual(items.map(\.title), ["0.2.0", "0.3.0-beta.1", "0.0.9", "needs 99"])   // http item dropped
        XCTAssertEqual(items[0].length, 1000); XCTAssertEqual(items[0].edSignature, "SIG==")
        XCTAssertEqual(items[0].releaseNotesURL, "https://example.test/notes/0.2.0.html"); XCTAssertEqual(items[1].channel, "beta")
        XCTAssertTrue(Appcast.parse(Data("not xml".utf8)).isEmpty)
    }

    func testChannelChoice() {
        let items = Appcast.parse(Data(Self.feed.utf8)); let sys = v("14.5")
        guard case .update(let s) = UpdatePolicy.decide(current: v("0.1.0"), items: items, channel: .stable, system: sys) else { return XCTFail() }
        XCTAssertEqual(s.title, "0.2.0")                       // stable never sees the beta
        guard case .update(let b) = UpdatePolicy.decide(current: v("0.1.0"), items: items, channel: .beta, system: sys) else { return XCTFail() }
        XCTAssertEqual(b.title, "0.3.0-beta.1")                // beta takes the newest
        XCTAssertEqual(UpdatePolicy.decide(current: v("0.2.0"), items: items, channel: .stable, system: sys), .upToDate)
        XCTAssertEqual(UpdatePolicy.decide(current: v("0.1.0"), items: [], channel: .stable), .upToDate)
        XCTAssertEqual(UpdateChannel.beta.sparkleChannels, ["beta"]); XCTAssertTrue(UpdateChannel.stable.sparkleChannels.isEmpty)
    }

    func testDowngradeRefused() {
        let items = Appcast.parse(Data(Self.feed.utf8))
        XCTAssertEqual(UpdatePolicy.decide(current: v("1.0.0"), items: items, channel: .stable, system: v("14.5")), .downgradeRefused(offered: "0.2.0"))
        let old = items.first { $0.title == "0.0.9" }!
        XCTAssertFalse(UpdatePolicy.mayInstall(old, over: v("0.1.0"), channel: .stable))
        XCTAssertFalse(UpdatePolicy.mayInstall(old, over: v("0.0.9"), channel: .stable))      // same version
    }

    func testStableNeverMovesOntoPrerelease() {
        let beta = Appcast.parse(Data(Self.feed.utf8))[1]
        XCTAssertFalse(UpdatePolicy.mayInstall(beta, over: v("0.1.0"), channel: .stable))
        XCTAssertTrue(UpdatePolicy.mayInstall(beta, over: v("0.1.0"), channel: .beta))
    }

    func testMinimumSystemFiltersItems() {
        let items = Appcast.parse(Data(Self.feed.utf8))
        guard case .update(let u) = UpdatePolicy.decide(current: v("0.1.0"), items: items, channel: .stable, system: v("14.0")) else { return XCTFail() }
        XCTAssertEqual(u.title, "0.2.0")                       // 5.0.0 needs macOS 99
    }

    func testTamperedArchiveRejected() throws {
        let item = Appcast.parse(Data(Self.feed.utf8))[0]
        XCTAssertNoThrow(try ArchiveIntegrity.verify(item, archiveBytes: 1000))
        XCTAssertThrowsError(try ArchiveIntegrity.verify(item, archiveBytes: 1001)) { XCTAssertEqual($0 as? ArchiveIntegrity.Failure, .wrongLength(expected: 1000, actual: 1001)) }
        var unsigned = item; unsigned.edSignature = nil
        XCTAssertThrowsError(try ArchiveIntegrity.verify(unsigned, archiveBytes: 1000)) { XCTAssertEqual($0 as? ArchiveIntegrity.Failure, .missingSignature) }
        var http = item; http.url = "http://example.test/a.zip"
        XCTAssertThrowsError(try ArchiveIntegrity.verify(http, archiveBytes: 1000)) { XCTAssertEqual($0 as? ArchiveIntegrity.Failure, .insecureURL) }
    }

    func testSafeToUpdateNow() {
        XCTAssertTrue(UpdateSafety.assess(UpdateActivity()).isSafe)
        let merge = UpdateSafety.assess(UpdateActivity(operations: ["app": .merge]))
        XCTAssertEqual(merge, .blocked(["Merge in progress in app"]))
        XCTAssertFalse(UpdateSafety.assess(UpdateActivity(agentRunActive: true)).isSafe)
        XCTAssertEqual(UpdateSafety.assess(UpdateActivity(runningAgents: 2)).reasons, ["2 agents are working"])
        let all = UpdateSafety.assess(UpdateActivity(operations: ["b": .rebase, "a": .applyPatches], agentRunActive: true, activeJobs: ["Push"]))
        XCTAssertEqual(all.reasons, ["Apply patches in progress in a", "Rebase in progress in b", "An agent run is active", "Push is running"])
    }

    func testCheckSchedule() {
        let now = Date()
        XCTAssertTrue(UpdatePolicy.isCheckDue(lastCheck: nil, now: now))
        XCTAssertFalse(UpdatePolicy.isCheckDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(UpdatePolicy.isCheckDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        XCTAssertTrue(UpdatePolicy.isCheckDue(lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testFeedPlaceholderIsNotConfigured() {
        XCTAssertFalse(UpdateFeed.isConfigured(UpdateFeed.defaultURL))
        XCTAssertTrue(UpdateFeed.isConfigured("https://github.com/o/r/releases/latest/download/appcast.xml"))
        XCTAssertFalse(UpdateFeed.isConfigured("garbage"))
    }

    func testSettingsRoundTrip() throws {
        var s = UpdateSettings(); s.channel = .beta; s.installWithoutAsking = true
        XCTAssertEqual(try JSONDecoder().decode(UpdateSettings.self, from: JSONEncoder().encode(s)), s)
        XCTAssertFalse(UpdateSettings().installWithoutAsking)
    }

    /// MCP: the actions exist at write tier and say so when no app is attached; with a service they report its status.
    func testUpdateActions() async throws {
        let reg = ActionRegistry.standard
        for id in ["update_check", "update_install"] { XCTAssertEqual(reg.action(id)?.tier, .write, id) }
        UpdateHub.shared.service = nil
        let none = try await reg.action("update_check")!.handler(ActionArgs([:]))
        XCTAssertTrue(none.contains("not running in this process"))
        struct Fake: UpdateService {
            func check() async -> UpdateStatus { UpdateStatus(state: .available, current: "0.1.0", available: "0.2.0", notesURL: "https://example.test/n") }
            func install() async -> UpdateStatus { UpdateStatus(state: .blocked, current: "0.1.0", reasons: ["Merge in progress in app"]) }
        }
        UpdateHub.shared.service = Fake(); defer { UpdateHub.shared.service = nil }
        let c = try await reg.action("update_check")!.handler(ActionArgs([:]))
        XCTAssertTrue(c.contains("0.2.0 is available"))
        let i = try await reg.action("update_install")!.handler(ActionArgs([:]))
        XCTAssertTrue(i.contains("held back: Merge in progress in app"))
    }
}
