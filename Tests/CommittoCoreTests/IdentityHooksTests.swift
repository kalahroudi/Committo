import XCTest
@testable import CommittoCore

/// GPG and agent signing, identity profiles and hooks, in temp repos with an isolated HOME, global config and GNUPGHOME.
final class IdentityHooksTests: XCTestCase {
    var root: URL!, repoDir: URL!
    var saved: [String: String?] = [:]
    var repo: GitRepository { GitRepository(url: repoDir) }
    /// Short, because gpg-agent and ssh-agent put sockets here and Unix socket paths are limited to about 104 bytes.
    var short: URL!
    var env: [String: String] {
        ["HOME": root.path, "GIT_CONFIG_GLOBAL": root.appendingPathComponent("gitconfig").path, "GIT_CONFIG_NOSYSTEM": "1",
         "GNUPGHOME": short.appendingPathComponent("g").path]
    }

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("committo-ident-\(UUID().uuidString)")
        short = URL(fileURLWithPath: "/tmp/cg\(UUID().uuidString.prefix(6))")
        repoDir = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: short.appendingPathComponent("g"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (k, v) in env { saved.updateValue(getenv(k).map { String(cString: $0) }, forKey: k); setenv(k, v, 1) }
        try await g(["config", "--global", "user.name", "Global"])
        try await g(["config", "--global", "user.email", "global@example.com"])
        try await g(["init", "-q", "-b", "main"])
    }
    override func tearDown() async throws {
        if Shell.which("gpgconf") != nil { _ = try? await Shell.run("gpgconf", ["--kill", "all"], env: env) }
        for (k, v) in saved { if let v { setenv(k, v, 1) } else { unsetenv(k) } }
        if let root { try? FileManager.default.removeItem(at: root) }
        if let short { try? FileManager.default.removeItem(at: short) }
    }

    @discardableResult func g(_ a: [String], env extra: [String: String] = [:]) async throws -> String {
        try await Shell.check("git", a, cwd: repoDir, env: env.merging(extra) { $1 })
    }
    func change() throws { try UUID().uuidString.write(to: repoDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8) }
    func commit(_ msg: String = "c", env extra: [String: String] = [:]) async throws {
        try change(); try await g(["add", "-A"]); try await g(["commit", "-q", "-m", msg], env: extra)
    }
    func status(env extra: [String: String] = [:]) async throws -> String {
        try await g(["log", "-1", "--format=%G?"], env: extra).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Signing

    func testGPGColonListingParsesKeysUserIdsAndState() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let text = """
        sec:u:255:22:AAAA1111BBBB2222:1700000000:::u:::scESC:::+::ed25519:::0:
        fpr:::::::::0123456789ABCDEF0123AAAA1111BBBB2222:
        grp:::::::::ABCDEF:
        uid:u::::1700000000::HASH::Ann Example <Ann@Example.com>::::::::::0:
        uid:r::::1700000000::HASH::Old Name <old@example.com>::::::::::0:
        uid:u::::1700000000::HASH::Colon\\x3a Name <c@example.com>::::::::::0:
        ssb:u:255:18:CCCC3333DDDD4444:1700000000::::::e:::+::cv25519::
        fpr:::::::::FFFFFFFFFFFFFFFFFFFFCCCC3333DDDD4444:
        sec:e:4096:1:EEEE5555FFFF6666:1500000000:1600000000::u:::scSC:::+::::::0:
        fpr:::::::::99999999999999999999EEEE5555FFFF6666:
        uid:e::::1500000000::HASH::Bob <bob@example.com>::::::::::0:
        sec:u:4096:1:1234123412341234:1500000000:::u:::eE:::+::::::0:
        fpr:::::::::00000000000000000000001234123412341234:
        """
        let keys = GPGKey.parse(colons: text, now: now)
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(keys[0].fingerprint, "0123456789ABCDEF0123AAAA1111BBBB2222", "the subkey fingerprint must not replace the primary one")
        XCTAssertEqual(keys[0].algorithm, "ed25519")
        XCTAssertEqual(keys[0].userIDs, ["Ann Example <Ann@Example.com>", "Colon: Name <c@example.com>"], "revoked uids are dropped, \\x3a decoded")
        XCTAssertEqual(keys[0].emails, ["ann@example.com", "c@example.com"])
        XCTAssertTrue(keys[0].isUsable)
        XCTAssertEqual(keys[0].shortID, "AAAA1111BBBB2222")
        XCTAssertEqual(keys[1].algorithm, "rsa4096")
        XCTAssertTrue(keys[1].isExpired); XCTAssertFalse(keys[1].isUsable)
        XCTAssertFalse(keys[2].canSign, "an encrypt-only key can't sign")

        var s = SigningSetup(); s.signCommits = true; s.format = "openpgp"; s.key = "AAAA1111BBBB2222"; s.program = nil
        XCTAssertTrue(Signing.diagnose(s, email: "ann@example.com", gpgKeys: keys).allSatisfy { !$0.contains("GPG key") })
        XCTAssertTrue(Signing.diagnose(s, email: "other@example.com", gpgKeys: keys).contains { $0.contains("no user id for other@example.com") })
        s.key = "EEEE5555FFFF6666"
        XCTAssertTrue(Signing.diagnose(s, email: nil, gpgKeys: keys).contains { $0.contains("has expired") })
        s.key = "DEADBEEF"
        XCTAssertTrue(Signing.diagnose(s, email: nil, gpgKeys: keys).contains { $0.contains("No secret GPG key") })
    }

    func testAgentListingAndSigningMethodDetection() {
        let keys = AgentKey.parse("ssh-ed25519 AAAAC3Nza Work key\nThe agent has no identities.\necdsa-sha2-nistp256 AAAAE2 \n")
        XCTAssertEqual(keys.map(\.blob), ["ssh-ed25519 AAAAC3Nza", "ecdsa-sha2-nistp256 AAAAE2"])
        XCTAssertEqual(keys[0].comment, "Work key")
        XCTAssertTrue(AgentKey.parse("The agent has no identities.\n").isEmpty)

        var s = SigningSetup()
        XCTAssertEqual(s.method, .gpg)
        s.format = "ssh"; s.key = "~/.ssh/id_ed25519.pub"
        XCTAssertEqual(s.method, .sshKeyFile)
        s.key = "ssh-ed25519 AAAA"
        XCTAssertEqual(s.method, .sshAgent)
        s.program = OnePassword.signer
        XCTAssertEqual(s.method, .onePassword)
        s.format = "x509"
        XCTAssertEqual(s.method, .x509)

        var missing = SigningSetup(); missing.format = "ssh"; missing.signCommits = true; missing.key = "ssh-ed25519 AAAA"
        missing.program = "/nonexistent/1Password.app/Contents/MacOS/op-ssh-sign"; missing.allowedSignersFile = nil
        XCTAssertTrue(Signing.diagnose(missing, email: nil).contains { $0.contains("1Password's signing helper was not found") })
    }

    func testGPGSigningWithARealKeyVerifiesAndExportsThePublicKey() async throws {
        try XCTSkipIf(Shell.which("gpg") == nil, "gpg not installed")
        let gen = try await Shell.run("gpg", ["--batch", "--pinentry-mode", "loopback", "--passphrase", "", "--quick-gen-key",
                                               "Ann <ann@example.com>", "ed25519", "sign", "1y"], env: env)
        try XCTSkipIf(!gen.ok, "gpg could not generate a key here: \(gen.stderr)")
        let keys = await Signing.gpgKeys(env: env)
        XCTAssertEqual(keys.count, 1)
        let key = try XCTUnwrap(keys.first)
        XCTAssertTrue(key.isUsable); XCTAssertEqual(key.emails, ["ann@example.com"])

        do { try await Signing.configureGPG(fingerprint: "not-hex", scope: .local(repo), env: env); XCTFail("must refuse") } catch is SigningError {}
        try await Signing.configureGPG(fingerprint: key.fingerprint, scope: .local(repo), signTags: true, env: env)
        let setup = await Signing.current(in: repo, env: env)
        XCTAssertEqual(setup.method, .gpg)
        XCTAssertEqual(setup.key, key.fingerprint)
        XCTAssertTrue(setup.signCommits && setup.signTags)
        XCTAssertEqual(setup.program, Shell.which("gpg"), "gpg.program is the full path so apps without Homebrew on PATH can sign")
        XCTAssertEqual(Signing.diagnose(setup, email: "ann@example.com", gpgKeys: keys), [])

        try await commit()
        let st = try await status()
        XCTAssertEqual(st, "G")
        let armored = try await Signing.gpgPublicKey(fingerprint: key.fingerprint, env: env)
        XCTAssertTrue(armored.contains("BEGIN PGP PUBLIC KEY BLOCK"))
        XCTAssertFalse(armored.contains("PRIVATE"))
    }

    func testAgentKeySigningGoesThroughTheAgent() async throws {
        try XCTSkipIf(Shell.which("ssh-agent") == nil || Shell.which("ssh-keygen") == nil, "ssh tools not installed")
        let sock = short.appendingPathComponent("a.sock").path
        // Foreground agent (-D) owned by the test, so it outlives the call that starts it and stops with the test.
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: try XCTUnwrap(Shell.which("ssh-agent")))
        agent.arguments = ["-D", "-a", sock]
        agent.standardOutput = FileHandle.nullDevice; agent.standardError = FileHandle.nullDevice
        try agent.run()
        defer { agent.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: sock) { try await Task.sleep(nanoseconds: 50_000_000) }
        try XCTSkipIf(!FileManager.default.fileExists(atPath: sock), "ssh-agent did not start")

        let file = try await Signing.generateKey(at: short.appendingPathComponent("k/id"), comment: "agent key")
        _ = try await Shell.check("ssh-add", [file.privateKeyPath.path], env: ["SSH_AUTH_SOCK": sock])
        try FileManager.default.removeItem(at: file.privateKeyPath)      // only the agent holds the private key now
        let keys = await Signing.agentKeys(socket: sock)
        let key = try XCTUnwrap(keys.first)
        XCTAssertEqual(key.blob, file.publicKey.split(separator: " ").prefix(2).joined(separator: " "))

        try await Signing.configureAgentKey(key, email: "global@example.com", program: nil, scope: .local(repo), env: env)
        let setup = await Signing.current(in: repo, env: env)
        XCTAssertEqual(setup.method, .sshAgent)
        try await commit(env: ["SSH_AUTH_SOCK": sock])
        let st = try await status()
        XCTAssertEqual(st, "G")

        // 1Password: same literal key, its helper as the program. Switching back to a file key clears the helper.
        try await Signing.configureAgentKey(key, email: "global@example.com", program: OnePassword.signer, scope: .local(repo), env: env)
        let op = await Signing.current(in: repo, env: env)
        XCTAssertEqual(op.method, .onePassword); XCTAssertEqual(op.program, OnePassword.signer)
        let other = try await Signing.generateKey(at: short.appendingPathComponent("k/file"), comment: "file key")
        try await Signing.configureSSH(key: other, email: "global@example.com", scope: .local(repo), env: env)
        let back = await Signing.current(in: repo, env: env)
        XCTAssertEqual(back.method, .sshKeyFile); XCTAssertNil(back.program)
    }

    func testProviderGPGKeyRequests() {
        let gh = GitHubProvider(token: "tok").gpgKeyRequest(title: "Mac", armoredKey: "-----BEGIN PGP PUBLIC KEY BLOCK-----")
        XCTAssertEqual(gh.url?.absoluteString, "https://api.github.com/user/gpg_keys")
        XCTAssertEqual(gh.httpMethod, "POST")
        let ghBody = JSONValue.parse(String(decoding: gh.httpBody ?? Data(), as: UTF8.self))
        XCTAssertEqual(ghBody?["armored_public_key"]?.string, "-----BEGIN PGP PUBLIC KEY BLOCK-----")
        let gl = GitLabProvider(token: "tok").gpgKeyRequest(title: "Mac", armoredKey: "K")
        XCTAssertEqual(gl.url?.absoluteString, "https://gitlab.com/api/v4/user/gpg_keys")
        XCTAssertEqual(JSONValue.parse(String(decoding: gl.httpBody ?? Data(), as: UTF8.self))?["key"]?.string, "K")
    }

    // MARK: Identity profiles

    func testProfilesApplyPerRepositoryAndClearBackToGlobal() async throws {
        try XCTSkipIf(Shell.which("ssh-keygen") == nil, "ssh-keygen not installed")
        var id = await repo.identity()
        XCTAssertEqual(id.name, "Global"); XCTAssertEqual(id.email, "global@example.com")
        XCTAssertFalse(id.hasLocalOverrides)

        let key = try await Signing.generateKey(at: short.appendingPathComponent("k/work"), comment: "work")
        let work = IdentityProfile(label: "Work", name: "Ann Work", email: "ann@acme.example",
                                   signing: ProfileSigning(format: "ssh", key: key.publicKeyPath.path), match: "github.com/acme")
        let personal = IdentityProfile(label: "Personal", name: "Ann", email: "ann@home.example", signing: .off, match: "~/Code")
        var store = IdentityProfiles([work, personal])

        try await repo.apply(work)
        id = await repo.identity()
        XCTAssertEqual(id.name, "Ann Work"); XCTAssertTrue(id.nameIsLocal && id.emailIsLocal && id.signingIsLocal)
        XCTAssertEqual(store.current(for: id)?.id, work.id)
        try await commit()
        let st = try await status(), author = try await g(["log", "-1", "--format=%ae"])
        XCTAssertEqual(st, "G", "the key was added to the repository's allowed signers, so it verifies")
        XCTAssertEqual(author.trimmingCharacters(in: .whitespacesAndNewlines), "ann@acme.example")

        try await repo.apply(personal)
        id = await repo.identity()
        XCTAssertFalse(id.signing.signCommits, "an off profile turns signing off here even if it were on globally")
        XCTAssertEqual(store.current(for: id)?.id, personal.id)

        try await repo.clearLocalIdentity()
        id = await repo.identity()
        XCTAssertEqual(id.email, "global@example.com"); XCTAssertFalse(id.hasLocalOverrides)
        XCTAssertNil(store.current(for: id))

        var bad = work; bad.email = "not an email"
        do { try await repo.apply(bad); XCTFail("must refuse") } catch is SigningError {}
        let after = await repo.identity()
        XCTAssertEqual(after.email, "global@example.com", "nothing is written when the profile is invalid")

        // Suggestions: longest match wins; ~ is the home folder; case is ignored.
        let acmeTeam = IdentityProfile(label: "Team", name: "A", email: "a@acme.example", match: "github.com/ACME/team")
        store.upsert(acmeTeam)
        XCTAssertEqual(store.suggestion(remoteURLs: ["git@github.com:acme/x.git", "https://github.com/acme/team-app"], path: "/w").map(\.label), "Team")
        XCTAssertEqual(store.suggestion(remoteURLs: ["https://github.com/acme/other"], path: "/w").map(\.label), "Work")
        XCTAssertEqual(store.suggestion(remoteURLs: [], path: "/Users/ann/Code/app", home: "/Users/ann").map(\.label), "Personal")
        XCTAssertNil(store.suggestion(remoteURLs: ["https://gitlab.com/x"], path: "/elsewhere", home: "/Users/ann"))

        // Saved data round-trips; older entries without newer fields still load.
        XCTAssertEqual(IdentityProfiles(data: store.encoded()), store)
        let old = IdentityProfiles(data: Data(#"{"profiles":[{"label":"Old","name":"O","email":"o@x.com"}]}"#.utf8))
        XCTAssertEqual(old.profiles.first?.label, "Old"); XCTAssertNil(old.profiles.first?.signing); XCTAssertEqual(old.profiles.first?.match, "")
        store.remove(acmeTeam.id)
        XCTAssertEqual(store.profiles.count, 2)
    }

    // MARK: Hooks

    func testHooksListDisableEnableAndSkipOnce() async throws {
        let dir = try await repo.hooks().directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pre = dir.appendingPathComponent("pre-commit")
        try "#!/usr/bin/env sh\necho 'blocked by hook' >&2\nexit 1\n".write(to: pre, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pre.path)

        var info = try await repo.hooks()
        XCTAssertFalse(info.isShared); XCTAssertNil(info.customPath)
        let hook = try XCTUnwrap(info.hooks.first { $0.name == "pre-commit" })
        XCTAssertEqual(hook.state, .active); XCTAssertEqual(hook.interpreter, "sh"); XCTAssertTrue(hook.preview.contains("blocked by hook"))
        XCTAssertEqual(info.commitHooks.map(\.name), ["pre-commit"])
        XCTAssertFalse(info.samples.contains { $0.name == "pre-commit" }, "an installed hook is not also listed as a sample")

        try change(); try await g(["add", "-A"])
        do { try await repo.commit("blocked", options: CommitOptions()); XCTFail("the hook must stop the commit") } catch {}
        try await repo.commit("skipped once", options: CommitOptions(skipHooks: true))
        let subject = try await g(["log", "-1", "--format=%s"])
        XCTAssertEqual(subject.trimmingCharacters(in: .whitespacesAndNewlines), "skipped once")

        try await repo.setHook("pre-commit", enabled: false)
        info = try await repo.hooks()
        XCTAssertEqual(info.hooks.first { $0.name == "pre-commit" }?.state, .disabled)
        XCTAssertTrue(info.commitHooks.isEmpty)
        try change(); try await g(["add", "-A"])
        try await repo.commit("hook off", options: CommitOptions())

        try await repo.setHook("pre-commit", enabled: true)
        let on = try await repo.hooks()
        XCTAssertEqual(on.hooks.first { $0.name == "pre-commit" }?.state, .active)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pre.path)
        let plain = try await repo.hooks()
        XCTAssertEqual(plain.hooks.first { $0.name == "pre-commit" }?.state, .notExecutable)
        try await repo.setHook("pre-commit", enabled: true)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: pre.path))

        do { try await repo.setHook("not-a-hook", enabled: false); XCTFail() } catch let e as HookError { XCTAssertEqual(e, .unknownHook("not-a-hook")) }
        do { try await repo.setHook("post-merge", enabled: false); XCTFail() } catch let e as HookError { XCTAssertEqual(e, .notFound("post-merge")) }
    }

    func testSharedHooksFolderIsDetectedAndNotChangedAndPushCanSkipPrePush() async throws {
        let shared = repoDir.appendingPathComponent(".githooks")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoDir.appendingPathComponent(".husky"), withIntermediateDirectories: true)
        let prePush = shared.appendingPathComponent("pre-push")
        try "#!/bin/sh\n# husky\nexit 1\n".write(to: prePush, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: prePush.path)
        try await g(["config", "core.hooksPath", ".githooks"])

        let info = try await repo.hooks()
        XCTAssertTrue(info.isShared); XCTAssertEqual(info.customPath, ".githooks"); XCTAssertEqual(info.manager, "Husky")
        XCTAssertEqual(info.directory.resolvingSymlinksInPath().path, shared.resolvingSymlinksInPath().path)
        XCTAssertEqual(info.pushHooks.map(\.name), ["pre-push"]); XCTAssertTrue(info.commitHooks.isEmpty)
        do { try await repo.setHook("pre-push", enabled: false); XCTFail("shared hooks must not be renamed") }
        catch let e as HookError { XCTAssertEqual(e, .shared(".githooks")) }
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: prePush.path))

        let bare = root.appendingPathComponent("origin.git")
        try await Shell.check("git", ["init", "-q", "--bare", "-b", "main", bare.path], env: env)
        try await g(["remote", "add", "origin", bare.path])
        try await commit()
        do { try await repo.push(remote: "origin", setUpstream: true); XCTFail("pre-push must stop the push") } catch {}
        try await repo.push(remote: "origin", setUpstream: true, skipHooks: true)
        let remote = try await Shell.check("git", ["--git-dir", bare.path, "rev-parse", "main"], env: env)
        let head = try await g(["rev-parse", "HEAD"])
        XCTAssertEqual(remote, head)
    }
}
