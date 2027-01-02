import XCTest
@testable import MacMuster

/// Guards on files that ship with or build the app but contain no Swift: the entitlements, the
/// privacy manifest and the release workflow. Each was wrong once without any test noticing
/// (security audit L9–L11), because nothing compiles or runs them before a release.
@MainActor
final class ShippingConfigTests: XCTestCase {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()

    private func repoFile(_ path: String) throws -> Data {
        try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
    }

    private func plist(_ path: String) throws -> [String: Any] {
        let object = try PropertyListSerialization.propertyList(from: try repoFile(path), format: nil)
        return try XCTUnwrap(object as? [String: Any], "\(path) must be a dictionary plist")
    }

    // MARK: - Entitlements (L10)

    /// The app needs no entitlement (see the comment in the file). Any key here is either a
    /// no-op that misdocuments the trust model — the two removed keys were not real entitlements —
    /// or a hardened-runtime exception such as `get-task-allow` or
    /// `disable-library-validation` that weakens every signed build. Adding one needs approval
    /// (AGENTS.md "Ask first") and an update to this test.
    func testEntitlementsGrantNothing() throws {
        let entitlements = try plist("entitlements.plist")
        XCTAssertEqual(entitlements.keys.sorted(), [],
            "entitlements.plist must stay empty; a new key needs approval and an explanation in the file")
    }

    // MARK: - Privacy manifest (L11)

    /// Apple's required-reason API categories, the source patterns that use each, and the
    /// reason codes Apple defines for it. A pattern match in `Sources/` means the category must
    /// be declared; a declared category nothing uses is a stale claim.
    private static let requiredReasonAPIs: [(category: String, pattern: String, validReasons: Set<String>)] = [
        ("NSPrivacyAccessedAPICategoryUserDefaults", #"\bUserDefaults\b"#,
         ["CA92.1", "1C8F.1", "C56D.1", "AC6B.1"]),
        ("NSPrivacyAccessedAPICategoryFileTimestamp",
         #"\b(modificationDate|creationDate|contentModificationDate|fileModificationDate|attributeModificationDate|st_mtim|st_mtimespec|st_birthtimespec)\b|\bstat\("#,
         ["DDA9.1", "C617.1", "3B52.1", "0A2A.1"]),
        ("NSPrivacyAccessedAPICategorySystemBootTime", #"\b(systemUptime|mach_absolute_time)\b"#,
         ["35F9.1", "8FFB.1", "3D61.1"]),
        ("NSPrivacyAccessedAPICategoryDiskSpace",
         #"\b(volumeAvailableCapacity\w*|volumeTotalCapacity|systemFreeSize|systemSize|statfs|statvfs)\b"#,
         ["85F4.1", "E174.1", "7D9E.1", "B728.1"]),
        ("NSPrivacyAccessedAPICategoryActiveKeyboards", #"\bactiveInputModes\b"#,
         ["3EC4.1", "54BD.1"]),
    ]

    private func allSourceText() throws -> String {
        let sources = Self.repoRoot.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty, "Precondition: found the Swift sources")
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    private func declaredReasons() throws -> [String: [String]] {
        let manifest = try plist("Resources/PrivacyInfo.xcprivacy")
        let entries = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        return Dictionary(entries.compactMap { entry in
            (entry["NSPrivacyAccessedAPIType"] as? String).map { ($0, entry["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func usedCategories() throws -> Set<String> {
        let source = try allSourceText()
        return Set(try Self.requiredReasonAPIs.filter { api in
            try NSRegularExpression(pattern: api.pattern)
                .firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil
        }.map(\.category))
    }

    /// Before L11 the manifest declared only UserDefaults while the app read file timestamps
    /// and the system uptime — an incomplete manifest App Store review rejects.
    func testPrivacyManifestDeclaresEveryRequiredReasonAPITheSourcesUse() throws {
        let missing = try usedCategories().subtracting(try declaredReasons().keys)
        XCTAssertEqual(missing.sorted(), [], "Used in Sources/ but not declared in PrivacyInfo.xcprivacy")
    }

    func testPrivacyManifestDeclaresNothingTheSourcesDoNotUse() throws {
        let stale = Set(try declaredReasons().keys).subtracting(try usedCategories())
        XCTAssertEqual(stale.sorted(), [], "Declared in PrivacyInfo.xcprivacy but no longer used")
    }

    func testPrivacyManifestReasonsAreApplesCodesForTheirCategory() throws {
        let valid = Dictionary(uniqueKeysWithValues: Self.requiredReasonAPIs.map { ($0.category, $0.validReasons) })
        let invalid = try declaredReasons().flatMap { category, reasons in
            reasons.isEmpty ? ["\(category): no reason"]
                : reasons.filter { !(valid[category]?.contains($0) ?? false) }.map { "\(category): \($0)" }
        }
        XCTAssertEqual(invalid.sorted(), [])
    }

    /// The offline contract (AGENTS.md): no tracking, no tracking domains, no collected data.
    func testPrivacyManifestDeclaresNoTrackingOrCollection() throws {
        let manifest = try plist("Resources/PrivacyInfo.xcprivacy")
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((manifest["NSPrivacyTrackingDomains"] as? [Any])?.count, 0)
        XCTAssertEqual((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
    }

    // MARK: - Release workflow (L9)

    /// The workflow's jobs, by name, as their raw text. Line-based rather than a YAML parse
    /// (no parser in Foundation, and no dependencies allowed): a job is a two-space-indented
    /// `name:` line under `jobs:`, and runs until the next one.
    private func jobs(in workflow: String) throws -> [String: String] {
        let lines = workflow.components(separatedBy: "\n")
        let start = try XCTUnwrap(lines.firstIndex(of: "jobs:"), "Precondition: workflow has a jobs: block")
        let header = try NSRegularExpression(pattern: #"^  ([A-Za-z0-9_-]+):\s*$"#)
        var result: [String: String] = [:]
        var current: String?
        for line in lines[(start + 1)...] {
            if let match = header.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let range = Range(match.range(at: 1), in: line) {
                current = String(line[range])
            } else if let current {
                result[current, default: ""] += line + "\n"
            }
        }
        return result
    }

    private func releaseWorkflow() throws -> String {
        try XCTUnwrap(String(data: try repoFile(".github/workflows/release.yml"), encoding: .utf8))
    }

    /// The job that can write releases must run no repository code: a build script with a write
    /// token in reach could replace a published release, and one with signing keys in reach
    /// could exfiltrate them along with it.
    func testReleaseWriteTokenAndRepositoryCodeNeverShareAJob() throws {
        let jobs = try jobs(in: try releaseWorkflow())
        XCTAssertEqual(jobs.keys.sorted(), ["build", "publish"], "Precondition: the two-job layout this test checks")
        let build = try XCTUnwrap(jobs["build"])
        let publish = try XCTUnwrap(jobs["publish"])

        XCTAssertFalse(build.contains("contents: write"), "The job that runs build scripts must not get a write token")
        XCTAssertFalse(build.contains("id-token: write"))
        XCTAssertFalse(publish.contains("actions/checkout"), "The write-token job must not check out repository code")
        XCTAssertFalse(publish.contains(".sh"), "The write-token job must not run repository scripts")
        XCTAssertFalse(publish.contains("secrets."), "Signing secrets belong to the build job only")
        XCTAssertTrue(publish.contains("needs: build"), "Publish only what the build produced")
    }

    func testReleaseWorkflowDefaultsToAReadOnlyToken() throws {
        let workflow = try releaseWorkflow()
        let topLevel = try XCTUnwrap(workflow.components(separatedBy: "\njobs:").first)
        XCTAssertTrue(topLevel.contains("permissions:\n  contents: read"),
            "A job that forgets its own permissions block must inherit read-only")
        XCTAssertFalse(topLevel.contains(": write"))
    }

    func testReleaseBuildIsGatedAndLeavesNoTokenInTheCheckout() throws {
        let build = try XCTUnwrap(try jobs(in: try releaseWorkflow())["build"])
        XCTAssertTrue(build.contains("environment: release"), "Signing secrets live behind the reviewer-gated environment")
        XCTAssertTrue(build.contains("persist-credentials: false"))
        XCTAssertTrue(build.contains("security delete-keychain"), "Developer ID keys must not stay on the runner")
    }

    /// Runner images carry betas and release candidates beside the release Xcode; picking the
    /// newest by name alone could ship a build from one.
    func testReleaseBuildSkipsPrereleaseXcode() throws {
        let build = try XCTUnwrap(try jobs(in: try releaseWorkflow())["build"])
        XCTAssertTrue(build.contains("grep -viE 'beta|release_candidate|_rc'"))
    }

    /// Supply chain: a tag can be moved to new code after review; a commit SHA cannot. Covers
    /// every workflow, so a new step cannot slip in on a tag.
    func testEveryWorkflowActionIsPinnedToACommitSHA() throws {
        let dir = Self.repoRoot.appendingPathComponent(".github/workflows")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { ["yml", "yaml"].contains($0.pathExtension) }
        XCTAssertFalse(files.isEmpty, "Precondition: found the workflows")
        let uses = try NSRegularExpression(pattern: #"^\s*(?:-\s*)?uses:\s*(\S+)"#, options: .anchorsMatchLines)
        let pinned = try NSRegularExpression(pattern: #"^(\./|docker://|[^@\s]+@[0-9a-f]{40}$)"#)
        let unpinned = try files.flatMap { file -> [String] in
            let text = try String(contentsOf: file, encoding: .utf8)
            return uses.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                guard let range = Range(match.range(at: 1), in: text) else { return nil }
                let ref = String(text[range])
                let isPinned = pinned.firstMatch(in: ref, range: NSRange(ref.startIndex..., in: ref)) != nil
                return isPinned ? nil : "\(file.lastPathComponent): \(ref)"
            }
        }
        XCTAssertEqual(unpinned, [])
    }
}
