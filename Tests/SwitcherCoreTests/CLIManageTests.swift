import Foundation
import Testing
@testable import SwitcherCore

/// Adding and removing CLI accounts, in a temporary HOME. Never the Trash (`toTrash: false`), never
/// a real CLI: the sign-in runs are fake shell scripts.
@Suite struct CLIManageTests {
    func signInCodex(_ box: CLIBox, _ p: CLIProfile, email: String, account: String) {
        let jwt = fakeJWT(["email": email])
        box.write(p.path + "/auth.json", box.json(["auth_mode": "chatgpt", "tokens": ["id_token": jwt, "refresh_token": "r", "account_id": account]]))
    }

    @Test func suggestedNamesCountFromTwoAndSortNaturally() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        #expect(profiles.suggestedName(.codex) == "account2")
        for _ in 0..<9 { try profiles.add(.codex, name: profiles.suggestedName(.codex)) }
        #expect(profiles.suggestedName(.codex) == "account11")
        // account2 … account10 in number order, after the default account.
        #expect(profiles.list(.codex).map(\.name) == ["default"] + (2...10).map { "account\($0)" })
        // A name already taken in another case, or a stray file, is skipped.
        box.write(box.env.profilesRoot(.claude) + "/account2", "not a folder")
        #expect(profiles.suggestedName(.claude) == "account3")
        // Finding #12: an orphaned Claude Keychain item for account3 is skipped too.
        let kc = MemoryCLIKeychain()
        kc.items[claudeKeychainService(configDir: box.env.profilesRoot(.claude) + "/account3")] = "{}"
        #expect(profiles.suggestedName(.claude, keychain: kc) == "account4")
    }

    @Test func accountsResolveByAUniqueEmail() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let a = try profiles.add(.codex, name: "a"), b = try profiles.add(.codex, name: "b")
        signInCodex(box, a, email: "One@Example.com", account: "acct-1")
        signInCodex(box, b, email: "two@example.com", account: "acct-2")
        #expect(profiles.resolve(.codex, "one@example.com")?.path == a.path)
        #expect(profiles.resolve(.codex, "two@example.com")?.path == b.path)
        // The same email in two folders: ambiguous, so neither.
        let c = try profiles.add(.codex, name: "c")
        signInCodex(box, c, email: "two@example.com", account: "acct-3")
        #expect(profiles.resolve(.codex, "two@example.com") == nil)
        #expect(profiles.resolve(.codex, "nobody@example.com") == nil)
    }

    @Test func duplicatesAreTheSameAccountNotTheSameEmail() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let a = try profiles.add(.codex, name: "a"), b = try profiles.add(.codex, name: "b"), c = try profiles.add(.codex, name: "c")
        signInCodex(box, a, email: "x@example.com", account: "acct-1")
        signInCodex(box, b, email: "x@example.com", account: "acct-1")
        signInCodex(box, c, email: "x@example.com", account: "acct-team")
        #expect(profiles.duplicates(of: b).map(\.path) == [a.path])
        #expect(profiles.duplicates(of: c).isEmpty)
        #expect(profiles.duplicates(of: try profiles.add(.codex, name: "d")).isEmpty)

        // Fallback to credentialFingerprint when accountKey/email is absent.
        let agy1 = try profiles.add(.agy, name: "one"), agy2 = try profiles.add(.agy, name: "two")
        box.write(agy1.path + "/antigravity-cli/antigravity-oauth-token", box.json(["token": ["refresh_token": "same-refresh"]]))
        box.write(agy2.path + "/antigravity-cli/antigravity-oauth-token", box.json(["token": ["refresh_token": "same-refresh"]]))
        #expect(profiles.duplicates(of: agy2, keychain: MemoryCLIKeychain()).map(\.path) == [agy1.path])
    }

    @Test func aCancelledAddLeavesNothingAndTheSharedItemsStay() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        box.write(box.home + "/.codex/config.toml", "model = \"x\"\n")
        box.write(box.home + "/.codex/sessions/one.jsonl", "keep")
        let p = try profiles.add(.codex, name: "new")
        #expect(box.isLink(p.path + "/sessions"))
        try profiles.discardUnsignedIn(p, keychain: MemoryCLIKeychain())
        #expect(!FS.exists(URL(fileURLWithPath: p.path)))
        #expect(box.read(box.home + "/.codex/config.toml") == "model = \"x\"\n")
        #expect(box.read(box.home + "/.codex/sessions/one.jsonl") == "keep")
    }

    @Test func aSignedInFolderIsNeverDiscarded() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.codex, name: "new")
        signInCodex(box, p, email: "x@example.com", account: "acct-1")
        #expect(throws: (any Error).self) { try profiles.discardUnsignedIn(p, keychain: MemoryCLIKeychain()) }
        #expect(FS.exists(URL(fileURLWithPath: p.path + "/auth.json")))
        // Nor the default account.
        try profiles.discardUnsignedIn(profiles.defaultProfile(.codex), keychain: MemoryCLIKeychain())
    }

    @Test func removeResetsThePointerAndKeepsTheDefaultFolder() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        box.write(box.home + "/.codex/sessions/one.jsonl", "keep")
        let p = try profiles.add(.codex, name: "work")
        try profiles.setActive(p)
        try profiles.remove(p, toTrash: false)
        #expect(!FS.exists(URL(fileURLWithPath: p.path)))
        #expect(profiles.active(.codex).isDefault)
        #expect(box.read(box.home + "/.codex/sessions/one.jsonl") == "keep")
        #expect(throws: (any Error).self) { try profiles.remove(profiles.defaultProfile(.codex), toTrash: false) }
        // Something outside the profiles folder is refused.
        let outside = CLIProfile(kind: .codex, name: "x", path: box.top + "/x", isDefault: false)
        box.mkdir(outside.path)
        #expect(throws: (any Error).self) { try profiles.remove(outside, toTrash: false) }
        #expect(FS.exists(URL(fileURLWithPath: outside.path)))
    }

    @Test func theLoginRunsInTheProfileWithNoTerminal() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.codex, name: "work")
        let fake = box.top + "/codex"
        box.write(fake, """
        #!/bin/sh
        [ -t 0 ] && echo "stdin is a terminal" && exit 3
        echo "login $*"
        printf '{"auth_mode":"chatgpt","tokens":{"refresh_token":"r","account_id":"a"}}' > "$CODEX_HOME/auth.json"

        """, mode: 0o755)
        let run = CLILoginRun(
            profile: p,
            binary: fake,
            workingDirectory: box.home,
            baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin", "SWITCHER_BYPASS": "1"])
        try run.start()
        #expect(run.wait() == 0)
        let said = run.output()
        #expect(said.contains("login login"), "output: \(said)")
        #expect(profiles.signIn(p, keychain: MemoryCLIKeychain()).state == .signedIn)
    }

    @Test func cancelAndTimeoutStopAWaitingLogin() throws {
        let box = CLIBox()
        let p = try CLIProfiles(env: box.env).add(.codex, name: "work")
        let fake = box.top + "/codex"
        // Waits for the browser forever, like a real login nobody finishes.
        box.write(fake, "#!/bin/sh\nexec sleep 60\n", mode: 0o755)
        let run = CLILoginRun(
            profile: p,
            binary: fake,
            workingDirectory: box.home,
            baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run.start()
        let started = Date()
        run.cancel(grace: 2)
        #expect(!run.isRunning)
        #expect(Date().timeIntervalSince(started) < 10)

        let run2 = CLILoginRun(
            profile: p,
            binary: fake,
            workingDirectory: box.home,
            baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run2.start()
        #expect(!run2.wait(timeout: 0.3).exited)
        run2.cancel(grace: 1)
        #expect(!run2.isRunning)
    }

    @Test func agyLoginStagesHomeMovesTokenViaRenameAndCleansUp() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.agy, name: "work")
        let fake = box.top + "/agy"
        box.write(fake, """
        #!/bin/sh
        set -eu
        [ "${AGY_CLI_CDE_AUTH_ACTION-}" = "login" ] || exit 4
        [ -z "${ANTIGRAVITY_GEMINI_DIR+x}" ] || exit 5
        [ -f "$HOME/.gemini/cache/antigravity-keyring-unavailable" ] || exit 6
        printf '{"token":{"access_token":"a","refresh_token":"r-agy"},"id_token_email":"agy@example.com"}' > "$HOME/.gemini/jetski-standalone-oauth-token"

        """, mode: 0o755)
        let run = CLILoginRun(
            profile: p,
            binary: fake,
            workingDirectory: box.home,
            baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin", "ANTIGRAVITY_GEMINI_DIR": "/other"])
        try run.start()
        #expect(run.wait() == 0)
        let tokenFile = p.path + "/antigravity-cli/antigravity-oauth-token"
        #expect(FS.exists(URL(fileURLWithPath: tokenFile)))
        #expect(box.mode(tokenFile) == 0o600)
        #expect(profiles.signIn(p, keychain: MemoryCLIKeychain()).state == .signedIn)
        #expect(profiles.identity(p, keychain: MemoryCLIKeychain())?.email == "agy@example.com")
        // Staging directory inside antigravity-cli was removed and real fake HOME was untouched.
        let children = try FileManager.default.contentsOfDirectory(atPath: p.path + "/antigravity-cli")
        #expect(!children.contains { $0.hasPrefix(".login-home-") })
        #expect(!FS.exists(URL(fileURLWithPath: box.home + "/.gemini/jetski-standalone-oauth-token")))

        // Failed login also removes its staging directory without creating a token file.
        let p2 = try profiles.add(.agy, name: "fail")
        let failFake = box.top + "/agy-fail"
        box.write(failFake, "#!/bin/sh\nexit 2\n", mode: 0o755)
        let failRun = CLILoginRun(profile: p2, binary: failFake, workingDirectory: box.home, baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try failRun.start()
        #expect(failRun.wait() == 2)
        let children2 = try FileManager.default.contentsOfDirectory(atPath: p2.path + "/antigravity-cli")
        #expect(!children2.contains { $0.hasPrefix(".login-home-") })
        #expect(!FS.exists(URL(fileURLWithPath: p2.path + "/antigravity-cli/antigravity-oauth-token")))
    }

    @Test func agyLoginShowsItsURLAndTakesThePastedCode() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.agy, name: "work")
        // Like the real agy: prints a URL, then reads the authorization code from its input.
        let fake = box.top + "/agy"
        box.write(fake, """
        #!/bin/sh
        printf 'Please visit the following URL to authorize the application:\\n\\nhttps://accounts.google.com/o/oauth2/auth?state=s1\\n\\nEnter the authorization code:\\n'
        IFS= read -r code || { echo 'Authentication failed: failed to read authorization code from stdin: EOF'; exit 1; }
        [ "$code" = "4/0Agood" ] || { echo 'Authentication failed: invalid_grant'; exit 1; }
        printf '{"token":{"access_token":"a","refresh_token":"r-agy"},"id_token_email":"agy@example.com"}' > "$HOME/.gemini/jetski-standalone-oauth-token"

        """, mode: 0o755)
        let run = CLILoginRun(profile: p, binary: fake, workingDirectory: box.home,
                              baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run.start()
        var url: URL?
        for _ in 0..<100 where url == nil { url = run.authorizationURL; if url == nil { usleep(50_000) } }
        #expect(url?.host == "accounts.google.com")
        #expect(!run.submitAuthorizationCode("two words"))
        #expect(run.submitAuthorizationCode("  4/0Agood\n"))
        #expect(!run.submitAuthorizationCode("4/0Agood"), "only the first code counts")
        #expect(run.wait() == 0)
        #expect(profiles.signIn(p, keychain: MemoryCLIKeychain()).state == .signedIn)

        // A wrong code ends in a failure that carries agy's own message.
        let p2 = try profiles.add(.agy, name: "wrong")
        let run2 = CLILoginRun(profile: p2, binary: fake, workingDirectory: box.home,
                               baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run2.start()
        for _ in 0..<100 where run2.authorizationURL == nil { usleep(50_000) }
        #expect(run2.submitAuthorizationCode("4/0Abad"))
        #expect(run2.wait() == 1)
        #expect(run2.output().contains("invalid_grant"))
        #expect(profiles.signIn(p2, keychain: MemoryCLIKeychain()).state == .signedOut)

        // Never answered, and cancelled: input is closed, so it ends instead of hanging.
        let p3 = try profiles.add(.agy, name: "never")
        let run3 = CLILoginRun(profile: p3, binary: fake, workingDirectory: box.home,
                               baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run3.start()
        run3.cancel(grace: 1)
        #expect(!run3.isRunning)
    }

    @Test(arguments: ["", "{", "{}", #"{"access_token":"old","expiry_date":1000}"#])
    func agyInvalidStagedTokenPreservesLogin(_ payload: String) throws {
        let box = CLIBox()
        let profile = try CLIProfiles(env: box.env).add(.agy, name: "work")
        let destination = profile.path + "/antigravity-cli/antigravity-oauth-token"
        let original = box.json(["token": ["refresh_token": "original"]])
        box.write(destination, original, mode: 0o600)
        let stage = try CLILoginRun.prepareAgyLoginStaging(for: profile)
        box.write(stage + "/.gemini/jetski-standalone-oauth-token", payload)
        #expect(throws: SwitcherError.self) {
            try CLILoginRun.finalizeAgyLoginStaging(loginHome: stage, for: profile, succeeded: true)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: destination)) == Data(original.utf8))
        #expect(!FileManager.default.fileExists(atPath: stage))
    }

    @Test func agyReloginPromotionFailureSurfacesNonZeroInsteadOfMaskingOldToken() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.agy, name: "work")
        let tokenFile = p.path + "/antigravity-cli/antigravity-oauth-token"
        box.write(tokenFile, box.json(["token": ["access_token": "old", "refresh_token": "r-old"], "id_token_email": "old@example.com"]), mode: 0o600)

        // Child exits 0 without writing staged jetski-standalone-oauth-token.
        let noWrite = box.top + "/agy-nowrite"
        box.write(noWrite, "#!/bin/sh\nexit 0\n", mode: 0o755)
        let run1 = CLILoginRun(profile: p, binary: noWrite, workingDirectory: box.home, baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run1.start()
        #expect(run1.wait() == 1)
        #expect(run1.promotionError != nil)
        #expect(run1.output().contains("without writing a sign-in token"))
        #expect(profiles.identity(p, keychain: MemoryCLIKeychain())?.email == "old@example.com")
        let left1 = try FileManager.default.contentsOfDirectory(atPath: p.path + "/antigravity-cli")
        #expect(!left1.contains { $0.hasPrefix(".login-home-") })

        // Destination replaced by a directory: promotion fails, surfaces non-zero, cleans up staging.
        let pDir = try profiles.add(.agy, name: "bad-dest")
        box.mkdir(pDir.path + "/antigravity-cli/antigravity-oauth-token")
        let goodChild = box.top + "/agy-good"
        box.write(goodChild, """
        #!/bin/sh
        printf '{"token":{"refresh_token":"r-new"}}' > "$HOME/.gemini/jetski-standalone-oauth-token"
        """, mode: 0o755)
        let run2 = CLILoginRun(profile: pDir, binary: goodChild, workingDirectory: box.home, baseEnvironment: ["HOME": box.home, "PATH": "/usr/bin:/bin"])
        try run2.start()
        #expect(run2.wait() == 1)
        #expect(run2.promotionError != nil)
        let left2 = try FileManager.default.contentsOfDirectory(atPath: pDir.path + "/antigravity-cli")
        #expect(!left2.contains { $0.hasPrefix(".login-home-") })
    }

    @Test func claudeLoginInterceptsBrowserCleansEnvAndForwardsCallbackOrCode() async throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let p = try profiles.add(.claude, name: "work")
        let envDump = box.top + "/env.txt"
        let browserFileDump = box.top + "/browser-path.txt"
        let fakeClaude = box.top + "/fake-claude"
        box.write(fakeClaude, """
        #!/usr/bin/env python3
        import http.server, os, subprocess, sys, threading, urllib.parse

        with open("\(envDump)", "w") as f:
            for k in ["ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_SECURESTORAGE_CONFIG_DIR", "BROWSER"]:
                f.write(f"{k}={os.environ.get(k, '<unset>')}\\n")

        browser = os.environ.get("BROWSER", "")
        with open("\(browserFileDump)", "w") as f:
            f.write(browser)

        got = threading.Event()
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", "https://platform.claude.com/oauth/code/success")
                self.end_headers()
                got.set()
            def log_message(self, *args): pass

        srv = http.server.HTTPServer(("127.0.0.1", 0), H)
        port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()

        print("Open manual: https://platform.claude.com/oauth/authorize?code=true&state=manual1", flush=True)
        redir = urllib.parse.quote(f"http://localhost:{port}/callback", safe="")
        subprocess.run([browser, f"https://claude.com/cai/oauth/authorize?code=true&redirect_uri={redir}&state=s1"], check=True)
        assert got.wait(timeout=10)
        srv.shutdown()
        """, mode: 0o755)

        let ambient = [
            "HOME": box.home,
            "PATH": "/usr/bin:/bin",
            "BROWSER": "/usr/bin/open",
            "ANTHROPIC_BASE_URL": "https://proxy.example",
            "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-ambient",
            "CLAUDE_CODE_USE_BEDROCK": "1",
            "CLAUDECODE": "1",
            "CLAUDE_CODE_ENTRYPOINT": "cli",
            "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/other",
        ]
        let run = CLILoginRun(profile: p, binary: fakeClaude, workingDirectory: box.home, autoOpenBrowser: false, baseEnvironment: ambient)
        try run.start()

        var captured: URL?
        for _ in 0..<100 where captured == nil {
            captured = run.capturedBrowserURL
            if captured == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        let url = try #require(captured)
        #expect(url.host == "claude.com")
        // Prefers captured localhost-callback URL over printed manual URL.
        #expect(run.authorizationURL == url)
        let port = try #require(run.callbackPort)
        #expect(port > 0)

        // Rejects wrong port and non-loopback host, accepts matching loopback callback URL.
        await #expect(throws: (any Error).self) {
            try await run.submitPaste("http://localhost:\(port + 1)/callback?code=c1")
        }
        await #expect(throws: (any Error).self) {
            try await run.submitPaste("https://evil.example:\(port)/callback?code=c1")
        }
        try await run.submitPaste("http://localhost:\(port)/callback?code=c1&state=s1")
        #expect(run.wait() == 0)

        let dumpedEnv = try #require(box.read(envDump))
        for k in ["ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_SECURESTORAGE_CONFIG_DIR"] {
            #expect(dumpedEnv.contains("\(k)=<unset>"), "expected \(k) unset in:\n\(dumpedEnv)")
        }
        let openerPath = try #require(box.read(browserFileDump))
        #expect(openerPath.contains("switcher-browser-"))
        let captureDir = (openerPath as NSString).deletingLastPathComponent
        #expect(!FS.exists(URL(fileURLWithPath: captureDir)), "browser capture temp dir should be cleaned up")

        // When autoOpenBrowser is true, BROWSER is left alone; manual code#state can be written to stdin.
        let p2 = try profiles.add(.claude, name: "manual")
        let fakeManual = box.top + "/fake-claude-manual"
        let browserOut2 = box.top + "/browser2.txt"
        box.write(fakeManual, """
        #!/bin/sh
        printf '%s' "${BROWSER-}" > '\(browserOut2)'
        echo 'https://claude.com/cai/oauth/authorize?code=true&state=s2'
        IFS= read -r code || exit 2
        [ "$code" = "c2#s2" ] || exit 3
        """, mode: 0o755)
        let run2 = CLILoginRun(profile: p2, binary: fakeManual, workingDirectory: box.home, autoOpenBrowser: true, baseEnvironment: ambient)
        try run2.start()
        var url2: URL?
        for _ in 0..<100 where url2 == nil {
            url2 = run2.authorizationURL
            if url2 == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        #expect(run2.capturedBrowserURL == nil)
        #expect(url2?.host == "claude.com")
        try await run2.submitPaste("c2#s2")
        #expect(run2.wait() == 0)
        #expect(box.read(browserOut2) == "/usr/bin/open")

        // Cancelling a run also cleans up the browser capture directory.
        let p3 = try profiles.add(.claude, name: "cancel")
        let sleepScript = box.top + "/fake-sleep"
        let capOut3 = box.top + "/browser3.txt"
        box.write(sleepScript, """
        #!/bin/sh
        printf '%s' "${BROWSER-}" > '\(capOut3)'
        exec sleep 30
        """, mode: 0o755)
        let run3 = CLILoginRun(profile: p3, binary: sleepScript, workingDirectory: box.home, autoOpenBrowser: false, baseEnvironment: ambient)
        try run3.start()
        for _ in 0..<60 where box.read(capOut3) == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let opener3 = try #require(box.read(capOut3))
        let capDir3 = (opener3 as NSString).deletingLastPathComponent
        #expect(FS.exists(URL(fileURLWithPath: capDir3)))
        run3.cancel(grace: 1)
        #expect(!FS.exists(URL(fileURLWithPath: capDir3)))
    }

    @Test func cliMetaAliasesValidateResolveAndCleanUpOnRemove() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let work = try profiles.add(.claude, name: "work")
        let side = try profiles.add(.claude, name: "side")
        let codexWork = try profiles.add(.codex, name: "work")

        // Validation: length, control chars, digits-only, duplicates per kind (case-insensitive).
        try CLIMeta.edit(box.env) { meta in
            try meta.setAlias(kind: .claude, name: "work", "Work Main")
            #expect(throws: (any Error).self) { try meta.setAlias(kind: .claude, name: "side", "work main") }
            #expect(throws: (any Error).self) { try meta.setAlias(kind: .claude, name: "side", "12345") }
            #expect(throws: (any Error).self) { try meta.setAlias(kind: .claude, name: "side", String(repeating: "a", count: 33)) }
            #expect(throws: (any Error).self) { try meta.setAlias(kind: .claude, name: "side", "bad\nname") }
            // Different CLI kind can use the same alias.
            try meta.setAlias(kind: .codex, name: "work", "Work Main")
            try meta.setAlias(kind: .claude, name: "side", "个人")
        }

        // File is private (0600) and survives reload.
        var st = stat()
        #expect(stat(CLIMeta.url(box.env).path, &st) == 0 && (st.st_mode & 0o777) == 0o600)
        let loaded = CLIMeta.load(box.env)
        #expect(loaded.alias(for: work) == "Work Main")
        #expect(loaded.alias(for: side) == "个人")
        #expect(loaded.alias(for: codexWork) == "Work Main")

        // CLIProfiles.resolve matches aliases case-insensitively without renaming folders.
        #expect(profiles.resolve(.claude, "work main")?.path == work.path)
        #expect(profiles.resolve(.claude, "个人")?.path == side.path)
        #expect(profiles.resolve(.codex, "Work Main")?.path == codexWork.path)

        // CLICommands.list populates alias and renders it in line().
        let groups = CLICommands.list(profiles, keychain: MemoryCLIKeychain())
        let workEntry = groups.first { $0.cli == "claude" }?.profiles.first { $0.name == "work" }
        #expect(workEntry?.alias == "Work Main")
        #expect(workEntry?.line().contains("Work Main (work)") == true)

        // Clearing an alias with empty string or nil removes it.
        try CLIMeta.edit(box.env) { try $0.setAlias(kind: .claude, name: "side", "   ") }
        #expect(CLIMeta.load(box.env).alias(for: side) == nil)

        // Removing a profile clears its alias too.
        try profiles.remove(work, toTrash: false)
        #expect(CLIMeta.load(box.env).alias(for: work) == nil)
        #expect(CLIMeta.load(box.env).alias(for: codexWork) == "Work Main")
    }

    @Test func launchCommandMatchesProfileType() throws {
        let box = CLIBox()
        let profiles = CLIProfiles(env: box.env)
        let defClaude = profiles.defaultProfile(.claude)
        let workClaude = try profiles.add(.claude, name: "work")
        let defCodex = profiles.defaultProfile(.codex)
        let altCodex = try profiles.add(.codex, name: "alt")

        #expect(CLIKind.claude.launchCommand(defClaude) == "env -u CLAUDE_CONFIG_DIR SWITCHER_BYPASS=1 claude")
        #expect(CLIKind.claude.launchCommand(workClaude) == "CLAUDE_CONFIG_DIR='\(workClaude.path)' claude")
        #expect(CLIKind.codex.launchCommand(defCodex) == "env -u CODEX_HOME SWITCHER_BYPASS=1 codex")
        #expect(CLIKind.codex.launchCommand(altCodex) == "CODEX_HOME='\(altCodex.path)' codex")
    }
}
