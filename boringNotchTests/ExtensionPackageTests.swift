// Copyright (c) 2026 Harsh Vardhan Goswami (@theboringhumane).
// Attribution applies to the extension platform contributions.

//
//  ExtensionPackageTests.swift
//  boringNotchTests
//
import Security
import XCTest
@testable import boringNotch

final class ExtensionPackageTests: XCTestCase {
    func testValidPackageIsRecognizedWithoutLoadingItsBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bnplugin")
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["Contents/Resources", "Contents/MacOS"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let manifest = ExtensionManifest(id: "com.example.lyrics", name: "Lyrics", version: "1.0.0", apiVersion: 1)
        try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("Contents/Resources/manifest.json"))
        let info = ["CFBundleIdentifier": manifest.id, "CFBundleExecutable": "Lyrics"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: root.appendingPathComponent("Contents/Info.plist"))
        try Data("fixture".utf8).write(to: root.appendingPathComponent("Contents/MacOS/Lyrics"))
        let (parsed, executable) = try ExtensionPackage.inspect(root)
        XCTAssertEqual(parsed, manifest)
        XCTAssertEqual(executable.lastPathComponent, "Lyrics")
    }

    func testManifestRequiresSupportedAPIAndSafeIdentifier() throws {
        try ExtensionManifest(id: "com.example.free-extension", name: "Lyrics", version: "1.0", apiVersion: 1).validate()
        for id in ["../escape", "a/../../escape", "", "/tmp/plugin", "com.plugin/evil", "com.plugin\n"] {
            XCTAssertThrowsError(try ExtensionManifest(id: id, name: "Lyrics", version: "1.0", apiVersion: 1).validate())
        }
        XCTAssertThrowsError(try ExtensionManifest(id: "com.example.plugin", name: "Lyrics", version: "1", apiVersion: 2).validate())
    }

    func testUnsignedPackageCannotPassSignatureCheck() {
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: URL(fileURLWithPath: "/tmp/nonexistent.bnplugin")))
    }

    func testPackageCannotUseExternalExecutableOrSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bnplugin")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        let manifest = ExtensionManifest(id: "com.example.plugin", name: "Example", version: "1", apiVersion: 1)
        try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("Contents/Resources/manifest.json"))
        let info = ["CFBundleIdentifier": manifest.id, "CFBundleExecutable": "../../outside"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: root.appendingPathComponent("Contents/Info.plist"))
        XCTAssertThrowsError(try ExtensionPackage.inspect(root))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/tmp"))
        XCTAssertThrowsError(try ExtensionPackage.inspect(root))
    }
    func testAnyPublisherCanBeApprovedButIdentityChangesRequireReview() throws {
        let suite = "extension-trust-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let independent = ExtensionPublisher(teamID: "INDEPENDENT", name: "Independent Developer", isDevelopment: false)
        let other = ExtensionPublisher(teamID: "DIFFERENT", name: "Another Developer", isDevelopment: false)
        XCTAssertFalse(ExtensionTrustStore.isApproved(independent, for: "com.example.free", defaults: defaults))
        ExtensionTrustStore.approve(independent, for: "com.example.free", defaults: defaults)
        XCTAssertTrue(ExtensionTrustStore.isApproved(independent, for: "com.example.free", defaults: defaults))
        XCTAssertFalse(ExtensionTrustStore.isApproved(other, for: "com.example.free", defaults: defaults))
        XCTAssertFalse(ExtensionTrustStore.isApproved(independent, for: "com.example.other", defaults: defaults))
        ExtensionTrustStore.remove("com.example.free", defaults: defaults)
        XCTAssertFalse(ExtensionTrustStore.isApproved(independent, for: "com.example.free", defaults: defaults))
    }

    func testLocalApprovalIsExplicitAndPinsIDAndCodeHashSeparatelyFromPublisherTrust() throws {
        let suite = "extension-local-trust-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = "com.example.local"
        let local = ExtensionPublisher(teamID: "", name: "Local", isDevelopment: false,
                                       codeHash: Data([1, 2, 3]), isLocalAdHoc: true)
        let signed = ExtensionPublisher(teamID: "TEAM", name: "Developer", isDevelopment: false)
        ExtensionTrustStore.approve(signed, for: id, defaults: defaults)
        XCTAssertFalse(ExtensionTrustStore.isApproved(local, for: id, defaults: defaults))
        ExtensionTrustStore.approve(local, for: id, defaults: defaults)
        XCTAssertTrue(ExtensionTrustStore.isApproved(local, for: id, defaults: defaults))
        XCTAssertFalse(ExtensionTrustStore.isApproved(local, for: "com.example.other", defaults: defaults))
        var changed = local
        changed.codeHash = Data([4, 5, 6])
        XCTAssertFalse(ExtensionTrustStore.isApproved(changed, for: id, defaults: defaults))
        for hash: Data? in [nil, Data()] {
            changed.codeHash = hash
            ExtensionTrustStore.approve(changed, for: id, defaults: defaults)
            XCTAssertFalse(ExtensionTrustStore.isApproved(changed, for: id, defaults: defaults))
        }
        // Persisted independently, including across a fresh defaults instance.
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(ExtensionTrustStore.isApproved(local, for: id, defaults: reopened))
        XCTAssertTrue(ExtensionTrustStore.isApproved(signed, for: id, defaults: reopened))
        ExtensionTrustStore.remove(id, defaults: defaults)
        XCTAssertFalse(ExtensionTrustStore.isApproved(local, for: id, defaults: defaults))
        XCTAssertFalse(ExtensionTrustStore.isApproved(signed, for: id, defaults: defaults))
        XCTAssertTrue(local.reviewIdentity.contains("no verified publisher or notarization"))
        XCTAssertTrue(local.reviewIdentity.contains("010203"))
    }

    @MainActor
    func testAdHocSignaturePolicyAndTamperRejection() throws {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["BN_ALLOW_DEVELOPMENT_EXTENSIONS"] != "1" else {
            throw XCTSkip("This test exercises Release policy, not the Debug development override.")
        }
        #endif
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Local.bnplugin")
        for path in ["Contents/MacOS", "Contents/Resources"] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let manifest = ExtensionManifest(id: "com.example.local-" + UUID().uuidString.lowercased(),
                                         name: "Local", version: "1", apiVersion: 1)
        let info = ["CFBundleIdentifier": manifest.id, "CFBundleExecutable": "Local", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let resource = bundle.appendingPathComponent("Contents/Resources/manifest.json")
        try JSONEncoder().encode(manifest).write(to: resource)
        let executable = bundle.appendingPathComponent("Contents/MacOS/Local")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        // Apple platform signing is not Developer ID notarized signing and must
        // not be reclassified as local just because the normal requirement fails.
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: executable))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundle.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        #if BN_LOCAL_ADHOC_EXTENSIONS
        let publisher = try ExtensionPackage.verifySignature(at: bundle)
        XCTAssertTrue(publisher.isLocalAdHoc)
        XCTAssertFalse(publisher.isDevelopment)
        XCTAssertFalse(try XCTUnwrap(publisher.codeHash).isEmpty)
        // Signature acceptance alone must not reach dlopen, even in an opted-in host.
        XCTAssertThrowsError(try ExtensionRuntime(url: bundle) { _, _, _ in }) { error in
            guard case ExtensionError.unapprovedPublisher = error else {
                return XCTFail("Expected runtime approval rejection, got \(error)")
            }
        }
        // Even a catalog claiming the local identity's team ID cannot accept it.
        XCTAssertThrowsError(try ExtensionInstallation.stage(source: bundle,
            directory: root.appendingPathComponent("staging"),
            expected: .init(id: manifest.id, version: manifest.version, publisherTeamID: publisher.teamID))) { error in
            guard case ExtensionError.unexpectedPackage = error else {
                return XCTFail("Expected catalog identity rejection, got \(error)")
            }
        }
        #else
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle))
        #endif
        try Data("tampered".utf8).write(to: resource)
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle))
        // Removing a signature is not a local signature either.
        let unsign = Process()
        unsign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        unsign.arguments = ["--remove-signature", executable.path]
        try unsign.run()
        unsign.waitUntilExit()
        XCTAssertEqual(unsign.terminationStatus, 0)
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle))
    }

    func testPublisherRequirementAndActivityModes() throws {
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(ExtensionPackage.publisherRequirement as CFString, [], &requirement), errSecSuccess)
        let legacy = Data(#"{"id":"com.example.free","name":"Free","version":"1","apiVersion":1}"#.utf8)
        let always = try JSONDecoder().decode(ExtensionManifest.self, from: legacy)
        XCTAssertNil(always.capabilities)
        var withActivities = always
        withActivities.capabilities = ["liveActivities"]
        try withActivities.validate()
        XCTAssertTrue(always.receivesUpdates(locked: false, awake: true, sessionActive: true, requested: true))
        var locked = always; locked.activation = .lockScreen
        XCTAssertFalse(locked.receivesUpdates(locked: false, awake: true, sessionActive: true, requested: true))
        XCTAssertTrue(locked.receivesUpdates(locked: true, awake: true, sessionActive: true, requested: true))
        XCTAssertFalse(locked.receivesUpdates(locked: true, awake: false, sessionActive: true, requested: true))
        XCTAssertFalse(always.receivesUpdates(locked: false, awake: true, sessionActive: true, requested: false))
    }

    func testTrustedTeamIDsAreStrictlyParsed() throws {
        XCTAssertEqual(ExtensionPackage.parseTrustedTeamIDs(""), [])
        XCTAssertEqual(ExtensionPackage.parseTrustedTeamIDs("$(BN_TRUSTED_EXTENSION_TEAM_IDS)"), [])
        XCTAssertEqual(ExtensionPackage.parseTrustedTeamIDs(" ABCDE12345, ABCDE12345\nZZZZZ00000 "),
                       ["ABCDE12345", "ZZZZZ00000"])
        // Wrong length, lowercase and requirement-language injection are all dropped.
        XCTAssertEqual(ExtensionPackage.parseTrustedTeamIDs("ABC abcde12345 ABCDE123456 \"X\"or\"Y\" ABCDE12345\""), [])
        XCTAssertNil(ExtensionPackage.trustedTeamRequirement(for: []))
        XCTAssertNil(ExtensionPackage.trustedTeamRequirement(for: ["not-a-team"]))
        let source = try XCTUnwrap(ExtensionPackage.trustedTeamRequirement(for: ["ABCDE12345", "ZZZZZ00000"]))
        XCTAssertEqual(source, #"anchor apple generic and (certificate leaf[subject.OU] = "ABCDE12345" or certificate leaf[subject.OU] = "ZZZZZ00000")"#)
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(source as CFString, [], &requirement), errSecSuccess)
    }

    func testTrustedTeamDoesNotAcceptAdHocOrPlatformSignatures() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("com.example.team.bnplugin")
        for path in ["Contents/MacOS", "Contents/Resources"] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let info = ["CFBundleIdentifier": "com.example.team", "CFBundleExecutable": "Team", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let executable = bundle.appendingPathComponent("Contents/MacOS/Team")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        // Apple's own platform binary has no team; trusting a team must not admit it.
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: executable, trustedTeamIDs: ["ABCDE12345"]))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundle.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        if let publisher = try? ExtensionPackage.verifySignature(at: bundle, trustedTeamIDs: ["ABCDE12345"]) {
            // Only the separate BN_LOCAL_ADHOC_EXTENSIONS path may accept ad-hoc code.
            XCTAssertTrue(publisher.isLocalAdHoc)
            XCTAssertFalse(publisher.isTrustedTeam)
        }
    }

    /// Opt-in: BN_TEST_TEAM_SIGN_IDENTITY="Apple Development: …" BN_TEST_TEAM_ID=XXXXXXXXXX swift test
    func testTrustedTeamAcceptsRealTeamSignatureWhenConfigured() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let identity = environment["BN_TEST_TEAM_SIGN_IDENTITY"], let team = environment["BN_TEST_TEAM_ID"] else {
            throw XCTSkip("Set BN_TEST_TEAM_SIGN_IDENTITY and BN_TEST_TEAM_ID to sign with a real certificate")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("com.example.team-signed.bnplugin")
        for path in ["Contents/MacOS", "Contents/Resources"] {
            try FileManager.default.createDirectory(at: bundle.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let info = ["CFBundleIdentifier": "com.example.team-signed", "CFBundleExecutable": "Team", "CFBundlePackageType": "BNDL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let resource = bundle.appendingPathComponent("Contents/Resources/manifest.json")
        try Data("{}".utf8).write(to: resource)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"),
                                         to: bundle.appendingPathComponent("Contents/MacOS/Team"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--options", "runtime", "--sign", identity, bundle.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)

        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle, trustedTeamIDs: []))
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle, trustedTeamIDs: ["ZZZZZ00000"]))
        let publisher = try ExtensionPackage.verifySignature(at: bundle, trustedTeamIDs: [team])
        XCTAssertTrue(publisher.isTrustedTeam)
        XCTAssertFalse(publisher.isLocalAdHoc)
        XCTAssertEqual(publisher.teamID, team)
        XCTAssertTrue(publisher.reviewIdentity.contains("not notarized"))
        try Data("tampered".utf8).write(to: resource)
        XCTAssertThrowsError(try ExtensionPackage.verifySignature(at: bundle, trustedTeamIDs: [team]))
    }

}
