import AppKit
import WebKit

/// Decides which URLs belong inside MailSpace and which belong to the user's
/// browser. Pure logic, kept separate from the delegate so it can be tested.
enum LinkRouter {
    /// Hosts (and their subdomains) that serve the *material* of the two
    /// surfaces rather than pages of their own: attachment bodies and inline
    /// images (`googleusercontent.com`), static assets (`gstatic.com`), the
    /// XHR endpoints Gmail and Calendar call (`googleapis.com`), and Gmail's
    /// alternate domain (`googlemail.com`, which serves nothing but Gmail).
    ///
    /// None of these is a destination a person means to visit, and the browser
    /// cannot fetch them anyway — an attachment body is readable only inside
    /// the account's session, which lives in this app's data store and nowhere
    /// else. Deliberately no `google.com`: that is where Docs, Drive, Meet,
    /// Maps and the rest live, and those are browser work.
    private static let inAppHosts = [
        "googlemail.com",
        "googleusercontent.com",
        "gstatic.com",
        "googleapis.com"
    ]

    /// Gmail routes outbound clicks through `https://www.google.com/url?q=…`.
    /// Unwrap it so the real destination decides in-app versus external —
    /// otherwise every external link would look like a Google link.
    ///
    /// The host test is `isGoogleDomain`, not a bare `hasSuffix`: without the
    /// dot boundary `notgoogle.com/url?q=…` unwrapped too, and since the
    /// webview then navigates to the *original* URL rather than the unwrapped
    /// one, a look-alike domain got to load inside the account's session.
    static func unwrapRedirect(_ url: URL) -> URL {
        guard
            let host = url.host?.lowercased(),
            isGoogleDomain(host) || matches(host: host, domain: "googlemail.com"),
            url.path == "/url",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let target = items.first(where: { $0.name == "q" || $0.name == "url" })?.value,
            let resolved = URL(string: target),
            resolved.scheme != nil
        else { return url }
        return resolved
    }

    /// What should happen to a URL the webview wants to go to.
    enum Destination: Equatable {
        /// Stays in the webview: this account's own Gmail and Calendar, the
        /// sign-in chain, the assets those surfaces load, and every non-web URL
        /// the page drives itself (`about:blank`, `blob:`, `data:`,
        /// `javascript:`).
        case allowInApp
        /// Not a page at all: a file body, on an endpoint that exists to serve
        /// one. It is fetched and saved here, on the session that can read it.
        case download(URL)
        /// A real web page somewhere else — the user's browser owns it.
        case openExternally(URL)
        /// A `mailto:` link, which MailSpace composes itself.
        case compose(URL)
        /// Not allowed to take over a frame at all, and nothing is done with it
        /// instead. Only `file:` reaches this today — see `refusedSchemes`.
        case refuse
    }

    /// Schemes no navigation may ever commit inside an account webview, in any
    /// frame.
    ///
    /// `file:` is here because of a drop, not because of a link. Dragging a
    /// file from Finder onto a part of the page that does not accept the drop
    /// makes WebKit's own drag controller fall back to *loading* it: a
    /// main-frame navigation arrives with `navigationType == .other` and a
    /// `file:` URL, and allowing it replaces the inbox with that file. The
    /// owner's place is gone and the tab has to be navigated back by hand.
    ///
    /// This is not the cross-scheme protection WebKit already applies to
    /// script-driven loads. The load comes from the drag controller rather than
    /// from the page, so WebKit permits it from an `https` origin exactly as it
    /// does from anywhere else, and it commits even for a file outside any
    /// `allowingReadAccessTo` grant (measured, `MAILSPACE_SELFTEST=drop`).
    ///
    /// Deliberately a small denylist rather than an allowlist of everything
    /// else. Refusing every unrecognised scheme would also refuse the schemes
    /// the app itself serves through a `WKURLSchemeHandler` — which is how the
    /// download and recovery probes load their fixture pages — and would change
    /// nothing for the rest, since a scheme WebKit cannot load fails on its own
    /// whether the policy allows it or not. `file:` is the one scheme that
    /// genuinely renders foreign local content in the account's tab.
    private static let refusedSchemes: Set<String> = ["file"]

    /// The single routing decision, shared by the navigation and popup paths.
    ///
    /// Only a genuine http(s) URL with a host is ever handed to the system.
    /// Google's sign-in SPA opens `about:blank` popups and iframes, and passing
    /// those to `NSWorkspace` is what makes macOS put up "There is no
    /// application set to open the URL about:blank".
    static func destination(for requested: URL) -> Destination {
        let url = unwrapRedirect(requested)

        guard let scheme = url.scheme?.lowercased() else { return .allowInApp }
        if refusedSchemes.contains(scheme) { return .refuse }
        if scheme == "mailto" { return .compose(url) }
        guard scheme == "http" || scheme == "https" else { return .allowInApp }
        guard let host = url.host, !host.isEmpty else { return .allowInApp }

        // Asked before `isInApp`, because a file body is not a destination and
        // the "is this one of our two surfaces" question has no useful answer
        // for it. See `isDownloadEndpoint`.
        if isDownloadEndpoint(url) { return .download(url) }
        return isInApp(url) ? .allowInApp : .openExternally(url)
    }

    /// The same decision, told which frame the navigation would take over and
    /// whether an `SSOEscort` covers it.
    ///
    /// Navigation *type* is deliberately not part of this. Gating the external
    /// hand-off on `.linkActivated` meant a `302`, a `window.location =` or a
    /// form POST put an arbitrary site inside the account's cookie jar, with
    /// MailSpace's injected scripts attached — `google.com/url?q=…` followed as
    /// `.other`, redirected, and the redirect was `.other` again.
    ///
    /// - `isMainFrameTarget`: false only for a subframe load. Gmail and
    ///   Calendar embed foreign content — ads, maps, tracked images — and
    ///   sending those to the browser would open a window per embed. A
    ///   subframe cannot navigate the page the user is looking at, so it stays.
    ///   `.refuse` is the exception that ignores the frame entirely: a `file:`
    ///   load is refused in a subframe too. WebKit's drag fallback aims at the
    ///   main frame in practice, but nothing about the rule depends on that,
    ///   and a local file has no business rendering in an embed either.
    /// - `isSSOEscorted`: a live `SSOEscort` pass authorises this one hop off
    ///   Google. A Workspace account is redirected to its own identity provider
    ///   on a host MailSpace has never heard of; handing that to the browser
    ///   would leave the sign-in unfinishable, because the browser has no
    ///   access to this account's data store. Everything that keeps the pass
    ///   narrow lives in `SSOEscort` — this function only obeys it.
    static func destination(for requested: URL, isMainFrameTarget: Bool, isSSOEscorted: Bool) -> Destination {
        let decision = destination(for: requested)
        guard case .openExternally = decision else { return decision }
        return isMainFrameTarget && !isSSOEscorted ? decision : .allowInApp
    }

    /// Whether an `SSOEscort` has any say over this navigation at all: only a
    /// whole page, on a host that would otherwise leave for the browser.
    ///
    /// The escort is consulted through this so a pass is never *spent* on a
    /// navigation that was going to stay in-app regardless — every Gmail hop
    /// would otherwise burn the budget a real sign-in needs.
    static func needsEscort(for requested: URL, isMainFrameTarget: Bool) -> Bool {
        guard isMainFrameTarget else { return false }
        if case .openExternally = destination(for: requested) { return true }
        return false
    }

    /// Whether a page belongs inside MailSpace.
    ///
    /// MailSpace hosts exactly two surfaces per account — its Gmail and its
    /// Calendar — and nothing else. It used to host *Google*, which is not the
    /// same thing at all: a calendar event's links are overwhelmingly Google
    /// links (Meet, Docs, Drive, Maps, Groups, a `google.com/url` wrapper), so
    /// clicking one satisfied "is Google, keep in-app" and got an in-app popup
    /// window with no address bar, no history and no extensions, instead of the
    /// browser the user asked for. Three things stay, each for a reason:
    ///
    /// - **The two surfaces**, via `AuthSurface.classify`, which already knows
    ///   `mail.google.com/mail/…` and `calendar.google.com/calendar/…` from
    ///   their marketing and help pages. This covers in-page navigation and the
    ///   modal popups Gmail and Calendar open onto themselves — print preview,
    ///   attachment and "show original" views, compose-in-a-new-window. Those
    ///   are not destinations; they are the mail UI in a second window, they
    ///   read the account's session, and the browser has no access to it.
    /// - **The whole sign-in chain**, by host. Handing `accounts.google.com` to
    ///   the browser would strand the sign-in: the browser cannot see this
    ///   account's data store, so whatever it signed in would not be this tab.
    ///   (A Workspace bounce to a customer's own identity provider leaves
    ///   Google entirely and is covered separately, by `SSOEscort`.)
    /// - **The asset hosts** in `inAppHosts`, which are payloads, not pages.
    ///
    /// Everything else — every other Google product included — is the browser's.
    static func isInApp(_ url: URL) -> Bool {
        guard let host = webHost(of: url) else { return false }

        if inAppHosts.contains(where: { matches(host: host, domain: $0) }) { return true }
        // By host rather than by `classify`, so the sign-up screen the chain
        // offers stays with the chain instead of being posted to the browser
        // halfway through signing in.
        if AuthSurface.isSignInHost(host) { return true }
        if case .app = AuthSurface.classify(url) { return true }
        return false
    }

    /// Whether this URL is a Google endpoint that serves a *file body* rather
    /// than a page.
    ///
    /// This is the routing bug the owner hit. v1.1.0 correctly stopped treating
    /// "is a Google host" as "belongs in the app" — but a Gmail attachment is
    /// not always served from `mail.google.com` or `googleusercontent.com`.
    /// A Drive-hosted attachment, a large attachment, and "Download" from the
    /// Drive-backed preview all come from `drive.usercontent.google.com`,
    /// `drive.google.com/uc?export=download` or a Docs `/export`, and those
    /// fell through to the browser — which, with "open links without bringing
    /// the browser forward" on, means a background Chrome tab that cannot even
    /// fetch the bytes, because the session lives only in this app's data
    /// store. Nothing appeared, nothing was written, nothing was logged.
    ///
    /// The fix is not to widen `isInApp` back to "Google stays": these are not
    /// pages and must not be *rendered* here either. They are recognised as
    /// what they are and downloaded, on the session that can read them.
    ///
    /// Narrow by construction — a first-party Google host **and** a path that
    /// only ever serves a payload. `drive.google.com/file/d/…/view`,
    /// `docs.google.com/document/d/…/edit` and every other product page are
    /// untouched and still leave for the browser.
    static func isDownloadEndpoint(_ url: URL) -> Bool {
        guard let host = webHost(of: url) else { return false }
        guard isGoogleDomain(host) || matches(host: host, domain: "googlemail.com") else { return false }

        // Drive's dedicated payload host. It serves file bodies and nothing
        // else — the same category as `mail-attachment.googleusercontent.com`,
        // under a name that happens to sit under `google.com`.
        if host == "drive.usercontent.google.com" { return true }

        let segments = url.path.split(separator: "/").map { $0.lowercased() }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        // `…/uc?export=download` — Drive's download endpoint, with and without
        // the `/u/N/` account index.
        if segments.last == "uc",
           items.contains(where: { $0.name.lowercased() == "export" && $0.value?.lowercased() == "download" }) {
            return true
        }
        // `…/d/<id>/export?format=pdf` — a Docs/Sheets/Slides export. The `/d/`
        // is what separates it from any other path ending in "export".
        if segments.last == "export", segments.contains("d") { return true }
        // Chat's attachment payload endpoint. `chat.google.com` itself is a
        // product surface and still leaves.
        if host == "chat.google.com", segments.first == "api",
           segments.dropFirst().first == "get_attachment_url" {
            return true
        }
        return false
    }

    /// Whether the page is Google's at all — the two surfaces, every other
    /// Google product, and the asset hosts.
    ///
    /// Not a routing decision: routing asks `isInApp`, which is far narrower.
    /// This answers the *security* question "is the tab still on Google", which
    /// is what `AuthSurface.provenance` and `SSOEscort` turn on. They have to
    /// keep asking the broad question: a commit on `drive.google.com` ends a
    /// sign-in chain, and must not instead be read as "a foreign page rendered"
    /// and pin an escort pass to it.
    static func isGoogleProperty(_ url: URL) -> Bool {
        guard let host = webHost(of: url) else { return false }

        if inAppHosts.contains(where: { matches(host: host, domain: $0) }) { return true }
        return isGoogleDomain(host)
    }

    /// The host of a real web URL, lowercased. `nil` for everything a page
    /// drives itself — `about:`, `blob:`, `data:`, `javascript:`, `mailto:` —
    /// none of which has a host to reason about.
    private static func webHost(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url.host?.lowercased()
    }

    /// The URL actually handed to the browser.
    ///
    /// The browser resolves a Google link against whichever Google account *it*
    /// is signed into, which need not be the MailSpace account the link came
    /// from — a Docs link out of a work inbox opening as a personal identity is
    /// an access-denied page at best and the wrong document at worst.
    /// `authuser=<address>` asks Google for the right one by name.
    ///
    /// Narrow on purpose:
    /// - only a first-party Google *product* host, from `authuserHosts`,
    ///   because the address is the user's and has no business travelling to
    ///   anyone else's server;
    /// - only when the link does not already name an account, so Google's own
    ///   `authuser=` and `/u/N/` always win;
    /// - the address, never the `/u/N` index, because every MailSpace account
    ///   is `/u/0/` in its own store while `/u/0` in a browser means "whichever
    ///   account signed in there first" — copying the index across would name
    ///   the wrong account with confidence.
    static func forBrowser(_ url: URL, accountEmail: String?) -> URL {
        guard
            let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty,
            takesAuthuser(url),
            !namesAnAccount(url),
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }

        // Percent-encoded by hand: a `+` in an address is a legal query
        // character, so `URLQueryItem` would leave it alone and Google would
        // read it as a space.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~@"))
        let encoded = email.addingPercentEncoding(withAllowedCharacters: allowed) ?? email
        components.percentEncodedQueryItems =
            (components.percentEncodedQueryItems ?? []) + [URLQueryItem(name: "authuser", value: encoded)]
        return components.url ?? url
    }

    /// The Google product hosts the account address may be attached to.
    ///
    /// An allowlist rather than `isGoogleProperty`, which is host-*shape* only
    /// — every `*.google.com` name passes it, and several of those serve
    /// third-party-authored code that can read the query string. The concrete
    /// one is `script.google.com`: anybody can deploy an Apps Script web app
    /// that anyone can access, mail or calendar-invite the link, and read
    /// `e.parameter.authuser` server-side in `doGet`. `sites.google.com` is the
    /// same shape through an embedded gadget reading `location.search`. Neither
    /// is in `inAppHosts` and neither classifies as `.app`, so both were
    /// handed to the browser with the owner's address appended — disclosing
    /// which MailSpace account opened the link, to a party who otherwise learns
    /// nothing from the click, and contradicting the invariant this function's
    /// own comment states.
    ///
    /// Only the products a signed-in Google identity actually resolves matter
    /// here; a host that is not on the list simply goes to the browser
    /// unchanged, which is what happened before the tagging existed at all.
    private static let authuserHosts = [
        "calendar.google.com",
        "chat.google.com",
        "contacts.google.com",
        "docs.google.com",
        "drive.google.com",
        "groups.google.com",
        "keep.google.com",
        "mail.google.com",
        "mail.googlemail.com",
        "meet.google.com",
        "photos.google.com",
        "tasks.google.com",
        "www.google.com"
    ]

    /// Whether this link may carry the account address to the browser.
    static func takesAuthuser(_ url: URL) -> Bool {
        guard let host = webHost(of: url) else { return false }
        return authuserHosts.contains(host)
    }

    /// Whether the link already says which Google account it is for: `authuser`
    /// in the query, or Google's `/u/N/` path index (`/mail/u/0/`,
    /// `/document/u/1/d/…`).
    static func namesAnAccount(_ url: URL) -> Bool {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if items.contains(where: { $0.name.lowercased() == "authuser" }) { return true }

        let segments = url.path.split(separator: "/")
        return segments.indices.contains { index in
            segments[index] == "u" && index + 1 < segments.count && segments[index + 1].allSatisfy(\.isNumber)
        }
    }

    /// `host` is `domain` itself or a subdomain of it. The dot matters:
    /// `notgoogle.com` is not `google.com`.
    static func matches(host: String, domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }

    /// True for `google.com` and its country variants (`google.co.uk`,
    /// `google.de`) plus any subdomain of them.
    ///
    /// The suffix after `google.` used to be "up to six letters and dots",
    /// which admits far more than country variants: `google.ev.io` and
    /// `google.hax.io` both fit, and both are a subdomain anyone who owns
    /// `ev.io` or `hax.io` can create — a look-alike that MailSpace would have
    /// loaded inside the account's session. Google's public suffixes have three
    /// shapes and no more, so they are matched as shapes.
    static func isGoogleDomain(_ host: String) -> Bool {
        // A fully-qualified name may carry the root dot; it names the same host.
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }

        guard let range = host.range(of: "google.", options: .backwards) else { return false }

        let before = host[..<range.lowerBound]
        guard before.isEmpty || before.hasSuffix(".") else { return false }

        return isGoogleSuffix(String(host[range.upperBound...]))
    }

    /// `com`, a bare country code (`de`, `co`, `jp`), or a country code under
    /// `co`/`com` (`co.uk`, `com.au`, `com.br`). Anything else is somebody
    /// else's domain with `google` for a label.
    private static func isGoogleSuffix(_ suffix: String) -> Bool {
        let labels = suffix.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isLetter) }) else { return false }

        switch labels.count {
        case 1:
            return labels[0] == "com" || labels[0].count == 2
        case 2:
            return (labels[0] == "co" || labels[0] == "com") && labels[1].count == 2
        default:
            return false
        }
    }

    /// Reduces a server-supplied download name to something that can only land
    /// inside the download directory.
    ///
    /// `suggestedFilename` comes from the `Content-Disposition` header, so it
    /// is whatever the server said. `../../Library/LaunchAgents/x.plist`
    /// resolved straight out of `~/Downloads` — and the collision loop never
    /// fired to catch it, because the escaped path was a new one.
    static func safeFilename(_ suggested: String) -> String {
        let last = (suggested as NSString).lastPathComponent
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            !trimmed.contains("/"),           // `lastPathComponent` of "/" is "/"
            !trimmed.allSatisfy({ $0 == "." }) // ".", "..", "…"
        else { return "download" }
        return trimmed
    }

    /// The longest a single path component may be on APFS and HFS+.
    ///
    /// **Bytes, not characters**, and that is the whole of this bug: 255 bytes
    /// is 255 Latin letters but only 127 Cyrillic ones, because UTF-8 spends
    /// two bytes on each. A suggested name past the limit made `open(2)` fail
    /// with `ENAMETOOLONG`, which WebKit reported back as
    /// `NSURLErrorCancelled (-999)` — the same code a cancelled download
    /// carries. So the file never appeared *and* the failure was read as the
    /// user changing their mind, and nothing was said. Measured on the owner's
    /// Mac: 204 characters saved, 264 and 404 vanished in silence.
    static let maxFilenameBytes = 255

    /// The longest prefix of `value` that fits in `maxBytes` of UTF-8, cut on a
    /// character boundary.
    ///
    /// Never on a byte boundary: half of a Cyrillic letter — or of an emoji,
    /// or of a combining sequence — is not a filename, and `String` would
    /// replace it with U+FFFD rather than refuse.
    static func truncated(_ value: String, toBytes maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard value.utf8.count > maxBytes else { return value }
        var result = ""
        var used = 0
        for character in value {
            let size = String(character).utf8.count
            guard used + size <= maxBytes else { break }
            result.append(character)
            used += size
        }
        return result
    }

    /// Assembles `<base><marker>.<ext>` so the whole component fits on disk.
    ///
    /// The room is always taken out of the *base*. Never out of the extension,
    /// because that is what decides which app opens the file; and never out of
    /// the collision marker, because " (2)" being trimmed away would make every
    /// candidate in `uniqueDestination` the same name and the loop would never
    /// end.
    static func fittedFilename(
        base: String,
        marker: String = "",
        extension ext: String,
        maxBytes: Int = maxFilenameBytes
    ) -> String {
        let tail = marker + (ext.isEmpty ? "" : ".\(ext)")
        // An "extension" long enough to leave no room for a name at all is not
        // an extension — a server can put anything after the last dot. Cut the
        // whole thing rather than hand back a file with no name.
        guard tail.utf8.count < maxBytes else {
            return truncated(base + tail, toBytes: maxBytes)
        }
        let head = truncated(base, toBytes: maxBytes - tail.utf8.count)
        guard head.isEmpty else { return head + tail }
        // The first character alone did not fit. `safeFilename`'s own fallback,
        // trimmed to whatever is left.
        return truncated("download", toBytes: maxBytes - tail.utf8.count) + tail
    }

    /// Picks a non-colliding destination in `directory`, appending " (2)",
    /// " (3)" … the way Safari does — and one the filesystem will actually
    /// accept, however long the server's suggestion was.
    static func uniqueDestination(in directory: URL, filename: String) -> URL {
        let name = safeFilename(filename)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension

        var candidate = directory.appendingPathComponent(
            fittedFilename(base: base, extension: ext)
        )
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }

        var counter = 2
        repeat {
            candidate = directory.appendingPathComponent(
                fittedFilename(base: base, marker: " (\(counter))", extension: ext)
            )
            counter += 1
        } while FileManager.default.fileExists(atPath: candidate.path)
        return candidate
    }
}

/// Tells a Google sign-in step apart from a signed-in Gmail/Calendar surface.
///
/// Two decisions hang off this, both in `NavigationPolicy`:
/// - a "Sign in" link may take over the tab it was clicked in instead of
///   opening a popup the tab never hears from again;
/// - a webview that went through the sign-in chain and then landed on an app
///   surface has finished authenticating, so its popup can close and the
///   account's stale tabs can be brought onto their real surfaces.
///
/// The app side is a positive allowlist on purpose. Google's auth chain has no
/// enumerable set of steps (identifier, password, TOTP, passkey, consent,
/// speed bumps, chooser), so a missing entry there would close a popup
/// mid-2FA; an unrecognised surface here just means "not done yet".
/// Pure logic, kept next to `LinkRouter` so it can be tested.
enum AuthSurface {
    enum Kind: Equatable {
        /// Part of the sign-in chain — the user is still authenticating.
        case signIn
        /// A signed-in Gmail/Calendar surface, i.e. one of MailSpace's own tabs.
        case app(AccountView)
        /// Everything else, marketing and help pages included.
        case other
    }

    /// Auth hosts that are not `accounts.google.<tld>`: the YouTube sign-in
    /// bridge, the device/passkey challenge helper, the short sign-in host, and
    /// the "Before you continue" consent screen, which renders in the middle of
    /// the chain for EU users. That last one matters for `provenance` — a page
    /// that actually renders mid-chain and is not listed here would be read as
    /// the chain ending.
    private static let signInHosts: Set<String> = [
        "accounts.youtube.com",
        "consent.google.com",
        "gds.google.com",
        "signin.google.com"
    ]

    /// First path segment under `/mail` or `/calendar` that means a marketing
    /// or documentation page rather than the product itself.
    private static let nonAppSegments: Set<String> = ["about", "help", "intl", "policies", "support"]

    /// Classifies on host and path only — query and fragment (`?pli=1`,
    /// `?authuser=`, `#inbox`, `?view=cm`) never change what a page is.
    static func classify(_ url: URL?) -> Kind {
        guard
            let url,
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased()
        else { return .other }

        let segments = url.path.split(separator: "/").map { $0.lowercased() }

        if isSignInHost(host) {
            // Creating a *brand new* Google account is not this tab's sign-in
            // finishing: there is no session the tab is waiting on, and the
            // identity that comes out of it is not the one the account record,
            // its name and its Keychain item describe. So it is an ordinary
            // page — it gets its own window rather than taking over the tab of
            // an account that already exists.
            return segments.contains("signup") ? .other : .signIn
        }

        switch host {
        case "mail.google.com", "mail.googlemail.com":
            return isAppPath(segments, root: "mail") ? .app(.mail) : .other
        case "calendar.google.com":
            return isAppPath(segments, root: "calendar") ? .app(.calendar) : .other
        default:
            return .other
        }
    }

    /// What a webview should remember about its sign-in after committing a page.
    enum Provenance: Equatable {
        /// A sign-in step: this webview is authenticating.
        case record
        /// The chain ended somewhere that is neither a sign-in step nor an app
        /// surface. Forget it — otherwise a much later, unrelated arrival on an
        /// app surface reads as a sign-in that has just finished and yanks the
        /// account's other tabs onto their home surfaces.
        case clear
        /// Says nothing either way; whatever is recorded stands.
        case keep
    }

    /// Only a *Google* page that is neither a sign-in step nor an app surface
    /// ends the chain — the marketing page a signed-out tab bounces to, a Drive
    /// preview, `myaccount.google.com`.
    ///
    /// A foreign host is left alone on purpose: a Workspace account signs in
    /// through its own identity provider on a host MailSpace cannot recognise,
    /// and clearing there would strand the very tabs the sign-in exists to
    /// bring back. Nothing else reaches a foreign host in an account webview's
    /// main frame — `NavigationPolicy` hands those to the browser unless this
    /// same flag is already set.
    ///
    /// The trade this makes: if Google ever routes the chain through a Google
    /// host that is not an auth host, completion is missed and the user is back
    /// to closing the popup by hand. That is recoverable; a flag that never
    /// clears silently reloads tabs out from under them.
    static func provenance(for url: URL?) -> Provenance {
        switch classify(url) {
        case .signIn:
            return .record
        case .app:
            // `didFinish` is what consumes the flag here; clearing on commit
            // would take it one callback too early.
            return .keep
        case .other:
            guard let url else { return .keep }
            // `isGoogleProperty`, not `isInApp`: the question here is whether
            // the tab is still on Google, and a Drive preview is a Google page
            // that ends the chain even though routing sends it to the browser.
            return LinkRouter.isGoogleProperty(url) ? .clear : .keep
        }
    }

    static func isSignInHost(_ host: String) -> Bool {
        let host = host.lowercased()
        if signInHosts.contains(host) { return true }
        return host.hasPrefix("accounts.") && LinkRouter.isGoogleDomain(host)
    }

    /// True when this URL is the view's own signed-in surface — which is both
    /// "authentication finished" and "this tab needs nothing done to it".
    static func isSignedIn(_ url: URL?, for view: AccountView) -> Bool {
        classify(url) == .app(view)
    }

    /// Whether a new-window request should take over the opener rather than
    /// become a popup.
    ///
    /// Only a clicked link qualifies. A scripted `window.open` gets a real
    /// window: its return value and the `window.opener` channel are part of the
    /// flow Google runs, and Gmail's own print, compose-in-a-new-window and
    /// "open in new window" all come through that way. And a window opened from
    /// a signed-in surface is left alone whatever it is — that page can hold an
    /// unsent draft.
    static func shouldLoadInOpener(requested: URL, openerURL: URL?, isLinkActivated: Bool) -> Bool {
        guard isLinkActivated, classify(requested) == .signIn else { return false }
        if case .app = classify(openerURL) { return false }
        return true
    }

    /// `/mail`, `/mail/`, `/mail/u/0/…` yes; `/mail/about/…`, `/calendar/help/…` no.
    private static func isAppPath(_ segments: [String], root: String) -> Bool {
        guard segments.first == root else { return false }
        guard segments.count > 1 else { return true }
        return !nonAppSegments.contains(segments[1])
    }
}

/// The narrow, expiring pass that lets one Google sign-in finish through a
/// customer's identity provider — and nothing else — inside the account's
/// webview.
///
/// What this replaces was a sticky per-webview flag. Any commit on an
/// `accounts.google.<tld>` page set it; only a *Google* page that was neither
/// sign-in nor app surface cleared it, and on a foreign host the rule was
/// "keep". So the first foreign page to load under the flag kept the flag on
/// for the next one, for the rest of the webview's life.
///
/// That was exploitable with no bug in Google at all. Mail a link to the
/// genuine authorization endpoint with an attacker's `redirect_uri`
/// (`accounts.google.com/o/oauth2/v2/auth?client_id=…&redirect_uri=https://evil.example/cb`):
/// the real Google consent page commits and arms the flag, the user presses
/// Continue, Google's `302` delivers the attacker's page into the account's
/// data store — and the tab then stays in "follow anything" mode indefinitely.
/// MailSpace has no address bar, so the page is indistinguishable from Google's
/// own.
///
/// The pass is therefore narrow, spent, and short-lived:
///
/// - **Armed** only by committing a Google sign-in step that is not a
///   *delegated* authorization endpoint. Those endpoints exist precisely to
///   hand the browser to an arbitrary third-party `redirect_uri`; MailSpace is
///   never that third party.
/// - **Re-armed** with a fresh budget every time the chain comes back and
///   commits another Google sign-in page — which is what a real SSO bounce
///   does.
/// - **Expires** after `timeToLive`, or after `hopBudget` escorted
///   destinations, whichever comes first.
/// - **Pinned** to one foreign host the moment a foreign page commits under
///   it: after that only that host (and Google, which never needs a pass) may
///   keep the tab. The IdP's own login POST still works; the attacker's landing
///   page cannot move the tab anywhere else.
/// - **Dropped** when the webview commits a Google page that is neither a
///   sign-in step nor an app surface, when the sign-in completes, and when the
///   webview is discarded.
///
/// The trade: an SSO chain that renders on one foreign host and then hands off
/// to a *second* one — a separate MFA provider, say — loses the pass and gets
/// the browser. That fails safe and the user can start the sign-in again;
/// a pass that never ends does not.
///
/// Pure logic with an injected clock, so all of it is testable.
enum SSOEscort {
    /// One sign-in step's pass. Long enough for a password manager, a TOTP app
    /// and a slow identity provider; short enough that a tab parked on a
    /// sign-in page is not a standing invitation.
    static let timeToLive: TimeInterval = 120

    /// How many escorted *destinations* one pass may authorise. Server
    /// redirects inside a navigation the pass already paid for are refunded
    /// (`didReceiveServerRedirectForProvisionalNavigation`), so a long redirect
    /// chain costs one.
    static let hopBudget = 6

    struct Pass: Equatable {
        var armedAt: Date
        var spent: Int = 0
        /// The foreign host that has actually rendered under this pass, once
        /// one has. From then on it is the only foreign host the pass covers.
        var landedHost: String?
    }

    enum Outcome: Equatable {
        /// Stays in the account's webview; keep this pass.
        case allow(Pass)
        /// The user's browser owns it.
        case deny
    }

    /// Whether committing this URL may arm a pass.
    static func arms(_ url: URL?) -> Bool {
        guard let url, AuthSurface.classify(url) == .signIn else { return false }
        return !isDelegatedAuthorization(url)
    }

    /// Google's OAuth authorization and consent endpoints — `/o/oauth2/v2/auth`,
    /// `/signin/oauth/consent`, `/o/oauth2/postmessageRelay`. They are Google
    /// pages on a Google host, and their entire purpose is to redirect to a
    /// `redirect_uri` chosen by whoever registered the client. Anyone can
    /// register one, so a pass armed here is a pass handed to a stranger.
    static func isDelegatedAuthorization(_ url: URL) -> Bool {
        url.path.split(separator: "/").contains { $0.lowercased().hasPrefix("oauth") }
    }

    /// The decision for one navigation that would otherwise leave for the
    /// browser (see `LinkRouter.needsEscort`).
    static func authorize(_ pass: Pass?, to url: URL, now: Date) -> Outcome {
        guard var pass else { return .deny }
        let age = now.timeIntervalSince(pass.armedAt)
        guard age >= 0, age <= timeToLive else { return .deny }
        guard pass.spent < hopBudget else { return .deny }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return .deny }
        if let landed = pass.landedHost, landed != host { return .deny }

        pass.spent += 1
        return .allow(pass)
    }

    /// What committing `url` does to the pass.
    static func afterCommit(_ pass: Pass?, of url: URL?, now: Date) -> Pass? {
        if arms(url) { return Pass(armedAt: now) }

        guard
            let url,
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased(), !host.isEmpty
        else {
            // `about:blank`, `blob:`, `data:`, nothing at all: says neither way.
            return pass
        }

        // `isGoogleProperty`, not `isInApp`: a Google page the router sends to
        // the browser (a Drive preview, `myaccount.google.com`) still ends the
        // chain. Reading it as "a foreign page rendered" would pin the pass to
        // a Google host and keep it alive instead.
        guard !LinkRouter.isGoogleProperty(url) else {
            // An app surface is left alone — `didFinish` there is what completes
            // the sign-in, and completing it drops the pass. Any other Google
            // page ends the chain, delegated authorization endpoints included.
            if case .app = AuthSurface.classify(url) { return pass }
            return nil
        }

        // A foreign page rendered. The pass now covers that host and no other.
        guard var pass else { return nil }
        pass.landedHost = host
        return pass
    }

    /// A server redirect inside a navigation the pass already authorised is
    /// part of that navigation, not a new destination.
    static func refunding(_ pass: Pass?) -> Pass? {
        guard var pass else { return nil }
        pass.spent = max(0, pass.spent - 1)
        return pass
    }
}

/// What a signed-out tab does when Google bounces its own load to a marketing
/// page instead of the sign-in form.
///
/// Measured 2026-12-11 on an empty data store: `calendar.google.com/calendar/u/0/r`
/// redirects to `accounts.google.com/ServiceLogin?passive=…`, and a *passive*
/// sign-in with no session redirects again, to
/// `workspace.google.com/intl/…/products/calendar`. That page is neither a
/// sign-in step nor an app surface, so `LinkRouter` handed it to the browser
/// and cancelled the load. The tab never committed anything and stayed white,
/// and the browser offered a "Sign in" that signed in the browser, not the
/// account. Every signed-out load ends that way once Google bounces it: a
/// fresh install, an expired session, the "click to sign in" re-navigation.
///
/// The bounce is replaced by Google's *interactive* sign-in for the view
/// (`signInURL`), loaded in the tab. `isInApp` is not widened: the marketing
/// page itself still never renders here, and a link the user clicks still
/// goes to the browser. Three things keep the rescue narrow:
///
/// - **The tab's own load.** The navigation chain must have started on the
///   view's own surface or on a sign-in step, and not with a click. A page the
///   signed-in surface navigates to directly is not a bounce, and a click is
///   the user asking for the browser — even one that passes through
///   `accounts.google.com` on the way out.
/// - **A Google page.** A foreign host is the browser's, or `SSOEscort`'s.
/// - **Once per load attempt, and not too often.** A rescue is spent until a
///   new chain starts on the view's own surface or the tab commits there. A
///   server redirect never starts a chain, so a bounced rescue gets today's
///   hand-off rather than a redirect loop. A commit on the surface re-arms it,
///   so a Google that committed the surface and bounced again each time could
///   still cycle; `rescueSpacing` caps that at one rescue per tab per spacing.
///
/// Pure logic; `NavigationPolicy` keeps one `State` per account webview.
enum SignedOutLanding {
    /// One main-frame navigation and its server redirects.
    struct Chain: Equatable {
        /// The request the chain started with.
        var start: URL
        /// Whether a click started it.
        var byClick: Bool
    }

    /// One account webview's memory between navigation callbacks.
    struct State: Equatable {
        /// The main-frame chain in flight, if any: one WebKit has started.
        var chain: Chain?
        /// The chain the last allowed navigation would start. It becomes
        /// `chain` only when WebKit starts a provisional navigation for it. A
        /// same-document navigation (`location.hash`, a `#` link) is decided
        /// too, but never starts, commits or fails, so promoting it at decide
        /// time left a chain in flight that a later scripted navigation was
        /// mistaken for a redirect of (measured 2026-12-11).
        var pending: Chain?
        /// A rescue was issued in this load attempt.
        var spent = false
        /// When the last rescue was issued; see `rescueSpacing`.
        var lastRescueAt: Date?
    }

    /// The least time between two rescues of one tab. Long enough that a
    /// re-armed rescue cannot spin, short enough that the next real load
    /// attempt (a recycle, "click to sign in") is rescued again.
    static let rescueSpacing: TimeInterval = 30

    /// Which failure is the rescued bounce's own cancellation.
    ///
    /// WebKit reports the cancelled bounce as `102` on the bounce's own
    /// `WKNavigation`, after the rescue load has started (measured 2026-12-11,
    /// `nav-probe`). Matching that object, not "a rescue is pending", keeps the
    /// mark from swallowing the rescue load's own `102`, and keeps another
    /// failure from using the mark up before the bounce's `102` arrives.
    /// Navigations are held strongly, so `===` never matches a reused address.
    struct Bounce<Navigation: AnyObject> {
        /// The provisional navigation WebKit last started.
        private(set) var current: Navigation?
        /// The navigation the rescue cancelled, until its failure arrives.
        private(set) var cancelled: Navigation?

        init() {}

        mutating func started(_ navigation: Navigation?) {
            current = navigation
        }

        /// The rescue cancelled the navigation in flight.
        mutating func rescued() {
            cancelled = current
        }

        /// Whether this failure is the rescue's own cancellation, which neither
        /// the landing chain nor the recycler must hear of.
        mutating func swallows(_ navigation: Navigation?, isPolicyCancellation: Bool) -> Bool {
            guard let navigation, navigation === cancelled else { return false }
            cancelled = nil
            return isPolicyCancellation
        }
    }

    enum Step: Equatable {
        /// The routing decision stands.
        case route(LinkRouter.Destination)
        /// Cancel this navigation and load this URL in the tab instead.
        case rescue(URL)
    }

    /// Google's interactive sign-in for a view, continuing to the view. No
    /// `passive` parameter: a passive sign-in without a session is exactly
    /// what bounces to the marketing page.
    static func signInURL(for view: AccountView) -> URL {
        let service: String
        switch view {
        case .mail: service = "mail"
        case .calendar: service = "cl"
        }
        // Encoded by hand, like `forBrowser`: `URLQueryItem` leaves `:` and
        // `/` alone, and the measured URL encodes them.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let target = view.url.absoluteString
        let encoded = target.addingPercentEncoding(withAllowedCharacters: allowed) ?? target
        return URL(string: "https://accounts.google.com/ServiceLogin?service=\(service)&continue=\(encoded)")!
    }

    /// The decision for one main-frame navigation of an account tab.
    ///
    /// Only `.other` can be a server redirect, so any other navigation type
    /// starts a new chain, and so does any navigation with no started chain in
    /// flight. A new chain waits in `pending` until `started`.
    static func decide(
        _ state: inout State,
        requested: URL,
        navigationType: WKNavigationType,
        view: AccountView,
        routed: LinkRouter.Destination,
        now: Date
    ) -> Step {
        let chain: Chain
        if let inFlight = state.chain, navigationType == .other {
            chain = inFlight
            // Anything but "stay" cancels the navigation, and the chain with it.
            if routed != .allowInApp { state.chain = nil }
            // A redirect never starts. If WebKit does start this one, it was a
            // new load (the app's own `load` is `.other` too), and the chain
            // is the one it starts, not the one it replaced.
            state.pending = routed == .allowInApp ? Chain(start: requested, byClick: false) : nil
        } else {
            chain = Chain(start: requested, byClick: navigationType == .linkActivated)
            if AuthSurface.isSignedIn(requested, for: view) { state.spent = false }
            state.chain = nil
            state.pending = routed == .allowInApp ? chain : nil
        }

        guard case .openExternally(let leaving) = routed,
              !state.spent, isBounce(leaving, chain: chain, view: view),
              state.lastRescueAt.map({ now.timeIntervalSince($0) >= rescueSpacing }) ?? true
        else { return .route(routed) }
        state.spent = true
        state.lastRescueAt = now
        return .rescue(signInURL(for: view))
    }

    /// WebKit started a provisional navigation: the one last decided. Its
    /// server redirects are now this chain's.
    static func started(_ state: inout State) {
        state.chain = state.pending
        state.pending = nil
    }

    /// The chain ended: it failed or became a download.
    static func ended(_ state: inout State) {
        state.chain = nil
    }

    /// The chain committed. Landing on the view's signed-in surface is a load
    /// that worked, so the next bounce gets a rescue again — even when the
    /// sign-in that led here started on a sign-in step rather than the surface.
    static func committed(_ state: inout State, at url: URL?, view: AccountView) {
        state.chain = nil
        if let url, AuthSurface.isSignedIn(url, for: view) { state.spent = false }
    }

    private static func isBounce(_ leaving: URL, chain: Chain, view: AccountView) -> Bool {
        guard !chain.byClick, LinkRouter.isGoogleProperty(leaving) else { return false }
        switch AuthSurface.classify(chain.start) {
        case .signIn: return true
        case .app(let surface): return surface == view
        case .other: return false
        }
    }
}

/// A set of objects held weakly and compared by identity.
///
/// `ObjectIdentifier` alone is not enough to remember "this webview went
/// through sign-in": the value is the object's address, and a later allocation
/// can reuse it, which would hand a fresh popup someone else's history. Holding
/// the object weakly makes a reused address fail the identity check instead.
struct WeakObjectSet<Element: AnyObject> {
    private struct Ref {
        weak var object: AnyObject?
    }

    private var refs: [ObjectIdentifier: Ref] = [:]

    var count: Int { refs.values.filter { $0.object != nil }.count }

    mutating func insert(_ object: Element) {
        refs = refs.filter { $0.value.object != nil }
        refs[ObjectIdentifier(object)] = Ref(object: object)
    }

    func contains(_ object: Element) -> Bool {
        refs[ObjectIdentifier(object)]?.object === object
    }

    /// Removes the object and says whether it really was in the set — the
    /// one-shot check that keeps sign-in completion from firing twice.
    @discardableResult
    mutating func remove(_ object: Element) -> Bool {
        let held = contains(object)
        refs[ObjectIdentifier(object)] = nil
        return held
    }
}

/// A dictionary keyed by object identity, holding its keys weakly.
///
/// Same reason as `WeakObjectSet`: `ObjectIdentifier` is the object's address
/// and the allocator reuses addresses, so a value left behind by a dead webview
/// must not be handed to whatever is allocated there next — here that would be
/// a fresh webview inheriting somebody else's live sign-in pass.
struct WeakObjectMap<Key: AnyObject, Value> {
    private struct Entry {
        weak var key: AnyObject?
        var value: Value
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    var count: Int { entries.values.filter { $0.key != nil }.count }

    subscript(key: Key) -> Value? {
        get {
            guard let entry = entries[ObjectIdentifier(key)], entry.key === key else { return nil }
            return entry.value
        }
        set {
            let id = ObjectIdentifier(key)
            guard let newValue else {
                entries[id] = nil
                return
            }
            entries = entries.filter { $0.value.key != nil }
            entries[id] = Entry(key: key, value: newValue)
        }
    }

    @discardableResult
    mutating func removeValue(forKey key: Key) -> Value? {
        let existing = self[key]
        entries[ObjectIdentifier(key)] = nil
        return existing
    }

    /// Every live pairing, with the keys held strongly for the duration of the
    /// call so the caller can act on them.
    ///
    /// Needed by the recycle retry ladder, which has to walk every tab it gave
    /// up on when the network comes back. Dead keys are skipped rather than
    /// reported as `nil`: a webview that has been released has nothing left to
    /// retry.
    func pairs() -> [(key: Key, value: Value)] {
        entries.values.compactMap { entry in
            guard let key = entry.key as? Key else { return nil }
            return (key: key, value: entry.value)
        }
    }
}

/// Decides whether a crashed webview may be reloaded again.
///
/// A page that keeps killing its WebContent process would otherwise reload
/// forever; after `limit` terminations inside `window` seconds the webview is
/// left alone until the burst ages out. Pure logic with an injected clock so it
/// can be tested without crashing a real process.
struct CrashThrottle {
    let limit: Int
    let window: TimeInterval

    private var bursts: [ObjectIdentifier: (count: Int, startedAt: Date)] = [:]

    init(limit: Int = 3, window: TimeInterval = 60) {
        self.limit = limit
        self.window = window
    }

    /// Records one termination and answers whether a reload should follow.
    mutating func shouldReload(_ key: ObjectIdentifier, now: Date = Date()) -> Bool {
        var burst = bursts[key] ?? (count: 0, startedAt: now)
        if now.timeIntervalSince(burst.startedAt) > window {
            burst = (count: 0, startedAt: now)
        }
        burst.count += 1
        bursts[key] = burst
        return burst.count <= limit
    }

    mutating func forget(_ key: ObjectIdentifier) {
        bursts[key] = nil
    }
}

/// The single navigation/UI delegate shared by every account webview.
///
/// - every link that is not this account's own Gmail or Calendar leaves for the
///   default browser, Google's other products included (R12)
/// - the popups that are part of the mail and calendar UI — sign-in, print,
///   attachment preview, compose in a new window — open as in-app child windows
///   on the same session, using the exact configuration WebKit hands over (KTD7)
/// - downloads land in `~/Downloads` (R13)
final class NavigationPolicy: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, NSWindowDelegate, WebViewDiscarding {
    /// Handles a `mailto:` link clicked inside a webview.
    var mailtoHandler: ((URL) -> Void)?

    /// Posts the "your download is ready" notification (G4). Injected rather
    /// than reached for: the notification centre belongs to
    /// `NotificationBridge`, which is the app's only delegate for it.
    var notifyDownloadFinished: ((URL) -> Void)?

    /// The address of the account a webview belongs to, so a Google link handed
    /// to the browser can name the account it came from (`LinkRouter.forBrowser`).
    /// Injected like the closures above — the account list belongs to
    /// `AccountStore`, and this object only ever sees data stores.
    var accountEmail: ((UUID) -> String?)?

    /// Which view an account tab's webview hosts; `nil` for a popup. Only an
    /// account tab is rescued from a signed-out landing (`SignedOutLanding`).
    var viewOf: ((WKWebView) -> AccountView?)?

    /// Fires when a signed-out landing is replaced by the sign-in page, with
    /// the load just issued, so the recycler can aim it like any other load.
    var onSignedOutRescue: ((WKWebView, URL) -> Void)?

    /// How a popup window is put on screen. The same seam as `Log.sink` and
    /// `TabRecycler.schedule`, and for the same reason: a self-test probe drives
    /// the real popup path, and no repository command may draw a window on
    /// anybody's display. Nothing in the app ever replaces this.
    var presentPopupWindow: (NSWindow) -> Void = { window in
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// How a download failure is put in front of the user. Replaced only by the
    /// probe that asserts a failed download says so — a modal alert cannot be
    /// answered by an automated run, and would be a window on screen.
    static var reportFailure: (_ title: String, _ detail: String) -> Void = { title, detail in
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Injected the same way the closures above are (KTD-S3) — no global
    /// lookup, and a probe can hand in its own scratch domain.
    private let settings: AppSettings

    init(settings: AppSettings = .shared) {
        self.settings = settings
        super.init()
    }

    /// Fires once when a webview on an account's data store finishes the Google
    /// sign-in chain, so that account's other tabs can leave their signed-out
    /// pages behind.
    var onSignInCompleted: ((UUID) -> Void)?

    /// Fires on every main-frame commit. The tab recycler's clock, and the
    /// health monitor's streak reset — `didCommit` is not raised for a
    /// same-document fragment change, which is exactly what both want.
    var onDidCommit: ((WKWebView) -> Void)?

    /// Fires when a main-frame navigation finishes. The unread poller uses the
    /// first one per mail webview so the Dock badge does not sit blank for a
    /// minute after launch.
    var onDidFinish: ((WKWebView) -> Void)?

    /// Fires when a main-frame navigation fails, provisionally or otherwise.
    /// The recycler's retry ladder hangs off this.
    var onNavigationFailed: ((WKWebView, Error) -> Void)?

    /// Fires alongside this class's own per-webview cleanup, so state kept
    /// elsewhere — the recycler's commit clock — dies with the object too.
    var onWebViewDiscarded: ((WKWebView) -> Void)?

    /// One in-app popup: the window, and the account whose data store it runs
    /// on so removing that account can take its popups with it.
    private struct Popup {
        let window: NSWindow
        let accountId: UUID?
        /// Whether this window has ever finished a page of its own.
        ///
        /// The one thing that separates a window the user is looking at — a
        /// print preview, a popped-out compose, a Drive page opened
        /// deliberately — from a window that only ever existed to carry a
        /// download. `webView.url != nil` was the old test and it is not that
        /// distinction: a popup whose download URL is set as the provisional
        /// one has a `url` and has still shown nobody anything, so an empty
        /// window stayed on screen, un-closable, and `hasPopup(for:)` then
        /// vetoed that account's recycling for the rest of the session.
        var hasShownAPage = false
    }

    /// One in-flight download, and the account whose data store it is running
    /// on. WebKit refuses to delete a store anything still holds, and a
    /// download holds one just as firmly as a webview does.
    private struct ActiveDownload {
        let download: WKDownload
        let accountId: UUID?
    }

    private var popupWindows: [ObjectIdentifier: Popup] = [:]
    private var downloads: [ObjectIdentifier: ActiveDownload] = [:]
    private var crashThrottle = CrashThrottle()
    /// Webviews that have been through a sign-in step. Landing on an app
    /// surface only means "signed in" for these — Gmail's own print and
    /// compose popups land on the very same URLs.
    ///
    /// Deliberately *not* the same state as `escorts`: this one may live as
    /// long as the user takes to get through 2FA, because all it decides is
    /// whether arriving on the inbox counts as a sign-in finishing. Letting a
    /// page off Google is the other question entirely, and it expires.
    private var sawSignIn = WeakObjectSet<WKWebView>()
    /// Live `SSOEscort` passes: the only thing that lets a foreign page take
    /// over an account webview's main frame.
    private var escorts = WeakObjectMap<WKWebView, SSOEscort.Pass>()
    /// Each account tab's `SignedOutLanding` memory: the chain in flight and
    /// whether this load attempt has had its rescue.
    private var landings = WeakObjectMap<WKWebView, SignedOutLanding.State>()
    /// Each account tab's last started navigation and the one a rescue
    /// cancelled, so that cancellation's `102` never reaches the recycler; see
    /// `SignedOutLanding.Bounce`.
    private var bounces = WeakObjectMap<WKWebView, SignedOutLanding.Bounce<WKNavigation>>()
    /// Webviews the crash throttle has stopped reloading. Held so the tab has a
    /// way back: without one, three terminations left it blank until the app
    /// was restarted.
    private var stalled = WeakObjectSet<WKWebView>()
    /// When an open panel last handed files to a webview. The only proxy there
    /// is for "an upload may be running here" — WebKit exposes no signal for a
    /// request body still going out (see G7 in `RecycleDecision`).
    private var lastOpenPanelAt = WeakObjectMap<WKWebView, Date>()
    /// Where each in-flight download is being written. The delegate is one
    /// shared object across every account's webviews, so "the download that
    /// just finished" is only answerable through the object itself. Cleared on
    /// both finish and failure, or it leaks an entry per download for the life
    /// of the process.
    private var destinations: [ObjectIdentifier: URL] = [:]
    /// Downloads already refused at the destination step, so WebKit's own
    /// failure callback does not tell the user a second time about one click.
    private var refused: Set<ObjectIdentifier> = []
    /// Downloads this app cancelled itself, when an account was removed out
    /// from under them. The only cancellation MailSpace can vouch for, and
    /// therefore the only failure it is allowed to swallow — see
    /// `shouldReportFailure`.
    private var cancelledByApp: Set<ObjectIdentifier> = []

    /// Hands a link to the browser (G2).
    ///
    /// `activates = false` keeps MailSpace frontmost when the browser is
    /// already running; a browser launching cold activates itself and nothing
    /// here stops it, which is what the checkbox's sublabel says.
    ///
    /// `from` is the webview the click happened in, which is how a Google link
    /// carries its account across (`LinkRouter.forBrowser`).
    private func openExternally(_ url: URL, from webView: WKWebView?, commandHeld: Bool = false) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = Self.activatesBrowser(
            openInBackground: settings.openLinksInBackground,
            commandHeld: commandHeld
        )
        configuration.addsToRecentItems = false
        // A hand-off that does not bring the browser forward is invisible from
        // inside MailSpace, and "I clicked and nothing happened" is exactly what
        // it looks like. The host only — never the path, which can carry a
        // message id.
        Log.info(
            "handed \(url.host ?? "a link") to the default browser"
                + (configuration.activates ? "" : " in the background")
        )
        NSWorkspace.shared.open(LinkRouter.forBrowser(url, accountEmail: email(of: webView)), configuration: configuration)
    }

    /// The address behind a webview's data store, if the app knows one. Every
    /// account webview runs on a store identified by the account's `id`, so
    /// this is the only link between a page and the identity it belongs to.
    private func email(of webView: WKWebView?) -> String? {
        guard let accountId = webView?.configuration.websiteDataStore.identifier else { return nil }
        return accountEmail?(accountId)
    }

    /// Whether handing the link over is allowed to take the screen (G2).
    ///
    /// ⌘-click means "put it over there and let me carry on", whatever the
    /// checkbox says — it can only ever force the quieter direction.
    static func activatesBrowser(openInBackground: Bool, commandHeld: Bool) -> Bool {
        !(openInBackground || commandHeld)
    }

    /// Where a download lands, and the one place that can refuse (G3, B5).
    ///
    /// Throwing rather than returning an optional is the point: this used to be
    /// `try? createDirectory` followed by handing WebKit a destination anyway,
    /// which is how a download could disappear with no feedback at all.
    static func downloadDestination(suggestedFilename: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: directory.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // `safeFilename` inside `uniqueDestination` is what keeps a
        // `../../Library/…` suggested filename inside the folder — more
        // load-bearing now that the folder is the user's choice, not less.
        return LinkRouter.uniqueDestination(in: directory, filename: suggestedFilename)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }

        guard let requested = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        // A `nil` target frame is a new window, which is as much "a whole page
        // the user will look at" as the main frame is.
        let isMainFrameTarget = navigationAction.targetFrame?.isMainFrame ?? true
        let isSSOEscorted = spendEscort(on: webView, requested: requested, isMainFrameTarget: isMainFrameTarget)
        let decision = LinkRouter.destination(
            for: requested,
            isMainFrameTarget: isMainFrameTarget,
            isSSOEscorted: isSSOEscorted
        )

        // `targetFrame` non-nil: a new window is not this tab's own navigation.
        if navigationAction.targetFrame?.isMainFrame == true, let view = viewOf?(webView) {
            var state = landings[webView] ?? SignedOutLanding.State()
            let step = SignedOutLanding.decide(
                &state,
                requested: requested,
                navigationType: navigationAction.navigationType,
                view: view,
                routed: decision,
                now: Date()
            )
            landings[webView] = state
            if case .rescue(let signIn) = step {
                Log.info(
                    "a signed-out \(view.displayName) tab was sent to \(requested.host ?? "a Google page"); "
                        + "loading Google's sign-in page in the tab instead"
                )
                var bounce = bounces[webView] ?? SignedOutLanding.Bounce()
                bounce.rescued()
                bounces[webView] = bounce
                decisionHandler(.cancel)
                // Never load from inside the webview's own policy callback.
                DispatchQueue.main.async { [weak self, weak webView] in
                    // A tab discarded in the meantime has no `landings` entry.
                    guard let self, let webView, self.landings[webView] != nil else { return }
                    webView.load(URLRequest(url: signIn))
                    self.onSignedOutRescue?(webView, signIn)
                }
                return
            }
        }

        switch decision {
        case .allowInApp:
            decisionHandler(.allow)

        case .refuse:
            // A file dropped on a part of the page that did not want it. A
            // page that *does* want one — a compose window — never gets here:
            // it takes the drop itself, WebKit hands it a real `File`, and no
            // navigation is attempted at all. So by the time this runs there is
            // nothing useful left to do with the file, and the only job is to
            // leave the tab exactly where it was. `.cancel` does that: no
            // provisional navigation, no commit, `webView.url` unchanged.
            //
            // Logged without the path, because a filename the owner chose is as
            // much his content as the mail is, and `log show` keeps it for days
            // where anything on this Mac can read it.
            Log.info("ignored a file dropped onto the page; MailSpace does not open local files")
            decisionHandler(.cancel)

        case .download(let url):
            // Recognised as a file body rather than a destination, and fetched
            // here because this is the only place the account's session exists.
            Log.info("downloading a file from \(url.host ?? "an unnamed host")")
            decisionHandler(.download)

        case .compose(let mailto):
            // Our own compose, never the system's default mail app — that
            // could be MailSpace itself and loop.
            mailtoHandler?(mailto)
            decisionHandler(.cancel)

        case .openExternally(let url):
            openExternally(url, from: webView, commandHeld: navigationAction.modifierFlags.contains(.command))
            decisionHandler(.cancel)
            closeIfNothingLeftToShow(webView, isMainFrameTarget: isMainFrameTarget)
        }
    }

    /// Closes a popup window whose only reason to exist has just gone to the
    /// browser, or turned out to be a file.
    ///
    /// WebKit asks for the window before the page says where it is going —
    /// `window.open()` and then `location = …` — so a link that belongs in the
    /// browser, or a URL that turns out to serve a file body, can only be
    /// recognised once the navigation arrives, by which time an empty window is
    /// already on screen. It has finished nothing, so there is nothing to lose
    /// by closing it, and leaving it would put back exactly the blank popup
    /// this routing exists to get rid of — with a second cost the empty window
    /// hides: `hasPopup(for:)` vetoes that account's tab recycling while it is
    /// open, and a window that can never be closed vetoes it forever.
    ///
    /// Keyed by identity rather than by a captured `weak` webview: a popup
    /// released before the hop to the next run loop turn used to leave its
    /// entry in `popupWindows` — the same permanent veto, arrived at the other
    /// way round.
    private func closeIfNothingLeftToShow(_ webView: WKWebView, isMainFrameTarget: Bool) {
        let key = ObjectIdentifier(webView)
        guard Self.shouldCloseEmptyPopup(
            isPopup: popupWindows[key] != nil,
            hasShownAPage: popupWindows[key]?.hasShownAPage ?? false,
            isMainFrameTarget: isMainFrameTarget
        ) else { return }

        // Never tear a webview down from inside its own navigation callback.
        DispatchQueue.main.async { [weak self] in
            self?.closePopup(key)
        }
    }

    /// Pure, so the rule is covered by a test rather than by a real popup.
    ///
    /// `hasShownAPage` is "this window has finished a page of its own", not
    /// "this webview has a URL". A print preview, a popped-out compose and a
    /// Google page opened on purpose have all finished one and are never closed
    /// here; a window opened for a download has finished nothing and never
    /// will, whatever URL its provisional navigation left behind.
    static func shouldCloseEmptyPopup(isPopup: Bool, hasShownAPage: Bool, isMainFrameTarget: Bool) -> Bool {
        isPopup && !hasShownAPage && isMainFrameTarget
    }

    /// Asks this webview's `SSOEscort` pass to cover one navigation, and spends
    /// a step of it when it does. Only ever consulted for a navigation that
    /// would otherwise leave for the browser, so ordinary Gmail traffic cannot
    /// burn the budget a real sign-in needs.
    private func spendEscort(on webView: WKWebView, requested: URL, isMainFrameTarget: Bool) -> Bool {
        guard LinkRouter.needsEscort(for: requested, isMainFrameTarget: isMainFrameTarget) else { return false }

        switch SSOEscort.authorize(escorts[webView], to: LinkRouter.unwrapRedirect(requested), now: Date()) {
        case .allow(let pass):
            escorts[webView] = pass
            return true
        case .deny:
            return false
        }
    }

    /// Whether the server said "save this, do not show it".
    ///
    /// Parsed rather than searched: the disposition type is the first token of
    /// the header, and `filename="attachment report.pdf"` must not be read as
    /// one.
    static func isAttachment(contentDisposition header: String?) -> Bool {
        guard let header else { return false }
        let type = header.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
        return type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "attachment"
    }

    /// Show it or save it. The whole download bug, in one predicate.
    ///
    /// This used to be `canShowMIMEType ? .allow : .download`, which asks only
    /// "can WebKit render these bytes" and never reads `Content-Disposition`.
    /// `canShowMIMEType` is true for `application/pdf`, images, text and HTML
    /// *even when the server said `attachment`* — so exactly the attachments a
    /// person downloads most often were rendered instead of saved. Gmail points
    /// a hidden frame at the attachment URL, so the render landed in a frame
    /// nobody can see: no file, no window, no error, no log line. "I click and
    /// nothing." Only types WebKit cannot render — zip, `.docx`,
    /// `octet-stream` — ever reached `.download`, which is why the feature
    /// looked fine whenever it was tested with a zip.
    ///
    /// The server's intent wins; `canShowMIMEType` stays as the fallback for a
    /// response that states no intent at all.
    ///
    /// Pure and static so the rule is covered by a test rather than by a real
    /// server.
    static func responsePolicy(isAttachment: Bool, canShowMIMEType: Bool) -> WKNavigationResponsePolicy {
        isAttachment || !canShowMIMEType ? .download : .allow
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")
        decisionHandler(
            Self.responsePolicy(
                isAttachment: Self.isAttachment(contentDisposition: disposition),
                canShowMIMEType: navigationResponse.canShowMIMEType
            )
        )
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        adopt(download, from: webView)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        adopt(download, from: webView)
    }

    /// Takes the download over *and* remembers whose data store it is running
    /// on, so removing that account can stop it.
    private func adopt(_ download: WKDownload, from webView: WKWebView) {
        download.delegate = self
        landingChainEnded(webView)
        downloads[ObjectIdentifier(download)] = ActiveDownload(
            download: download,
            accountId: webView.configuration.websiteDataStore.identifier
        )
        // A `target="_blank"` or `window.open` download opened a window first
        // and then turned out to be a file, so the window has nothing to show
        // and never will — whatever URL its provisional navigation left on it.
        // A popup that has finished a page of its own (a print preview, a Drive
        // page, a popped-out compose the user is downloading from) has, and is
        // left alone; see `shouldCloseEmptyPopup`.
        closeIfNothingLeftToShow(webView, isMainFrameTarget: true)
    }

    /// Keeps the webview's sign-in provenance in step with what it just landed
    /// on. Provenance is what separates a real sign-in from Gmail's print and
    /// compose popups, which finish on the same `mail.google.com/mail/u/0/…`
    /// URLs — and clearing it is what stops a tab that merely passed through
    /// `accounts.google.com` from claiming a sign-in hours later.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        switch AuthSurface.provenance(for: webView.url) {
        case .record: sawSignIn.insert(webView)
        case .clear: sawSignIn.remove(webView)
        case .keep: break
        }
        // The off-Google pass is kept separately and on much stricter terms;
        // see `SSOEscort`.
        escorts[webView] = SSOEscort.afterCommit(escorts[webView], of: webView.url, now: Date())
        if var state = landings[webView], let view = viewOf?(webView) {
            SignedOutLanding.committed(&state, at: webView.url, view: view)
            landings[webView] = state
        }
        onDidCommit?(webView)
    }

    /// The navigation `decidePolicyFor` last allowed has really started; see
    /// `SignedOutLanding.State.pending`.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard var state = landings[webView] else { return }
        SignedOutLanding.started(&state)
        landings[webView] = state
        var bounce = bounces[webView] ?? SignedOutLanding.Bounce()
        bounce.started(navigation)
        bounces[webView] = bounce
    }

    /// A main-frame navigation that never arrived. Neither of these existed
    /// before; the recycler needs them so a failed rebuild retries twice and
    /// then stops, rather than leaving the tab blank or looping.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, navigation: navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navigationFailed(webView, navigation: navigation, error: error)
    }

    private func navigationFailed(_ webView: WKWebView, navigation: WKNavigation?, error: Error) {
        // The rescued bounce's own `102` arrives after the rescue load was
        // issued: it must not end that load's chain or reach the recycler.
        if var bounce = bounces[webView] {
            let swallowed = bounce.swallows(navigation, isPolicyCancellation: RecycleDecision.isPolicyCancellation(error))
            bounces[webView] = bounce
            if swallowed { return }
        }
        landingChainEnded(webView)
        onNavigationFailed?(webView, error)
    }

    private func landingChainEnded(_ webView: WKWebView) {
        guard var state = landings[webView] else { return }
        SignedOutLanding.ended(&state)
        landings[webView] = state
    }

    /// A `302` inside a navigation the pass already authorised is that same
    /// navigation, so it must not cost another destination out of the budget.
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        escorts[webView] = SSOEscort.refunding(escorts[webView])
    }

    /// Sign-in is finished the moment a webview that was authenticating settles
    /// on an app surface. `didFinish` rather than `decidePolicyFor` is what
    /// makes that safe: signed out, `mail.google.com/mail/u/0/` only ever
    /// appears as a redirect hop back to `accounts.google.com`, so a *finished*
    /// navigation there is itself the proof the session took.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A popup that gets this far has shown the user a page, so it is a
        // window in its own right and nothing may close it out from under them.
        // A response that becomes a download never commits and never finishes,
        // which is exactly how the two are told apart.
        popupWindows[ObjectIdentifier(webView)]?.hasShownAPage = true
        onDidFinish?(webView)
        guard case .app = AuthSurface.classify(webView.url) else { return }
        completeSignIn(for: webView)
    }

    // MARK: - What the recycler is allowed to ask

    /// Whether a sign-in is in flight in this webview — a live `SSOEscort` pass
    /// or an unresolved provenance flag. Either means the chain is mid-flight
    /// even though the page may currently classify as an app surface.
    func isAuthenticating(_ webView: WKWebView) -> Bool {
        sawSignIn.contains(webView) || escorts[webView] != nil
    }

    /// Marks a webview as mid sign-in. "Reload Tab" uses it to carry the flag
    /// from the webview it discards to the fresh one, so the fresh webview
    /// landing on an app surface still completes the sign-in.
    func markAuthenticating(_ webView: WKWebView) {
        sawSignIn.insert(webView)
    }

    /// Whether the crash throttle has given up on this webview.
    func isStalled(_ webView: WKWebView) -> Bool {
        stalled.contains(webView)
    }

    /// Puts a webview on the stall list without a crash having caused it.
    ///
    /// The list used to be reachable only from a WebContent process
    /// *termination*, so a webview whose only navigation failed — the state a
    /// recycle onto a dead network leaves behind — was invisible to
    /// `recoverIfStalled` and had no way back at all. The recycler's retry
    /// ladder hands the tab here when it runs out, and selecting the tab or
    /// pressing ⌘R then brings it back exactly as it does for a crash.
    func markStalled(_ webView: WKWebView) {
        stalled.insert(webView)
    }

    /// Takes a webview back off the stall list without reloading it.
    ///
    /// The counterpart to `markStalled`, for a tab that has already come back
    /// on its own — the recycler's automatic rescue when the network returns,
    /// and any commit on a webview it had given up on. `recoverIfStalled`
    /// removes the token *and* re-navigates, which is the wrong pair of things
    /// to do to a page that is already loaded: it would throw away the scroll
    /// position and whatever was typed since. Leaving the token on instead is
    /// what used to make a healed tab unrecyclable and then reload it the next
    /// time the user looked at it.
    func clearStalled(_ webView: WKWebView) {
        stalled.remove(webView)
    }

    /// Whether any popup window is open on this account's data store — a
    /// popped-out compose, a print sheet, an OAuth window whose
    /// `window.opener` channel dies if the opener is replaced.
    func hasPopup(for accountId: UUID) -> Bool {
        popupWindows.values.contains { $0.accountId == accountId }
    }

    /// Whether a download is running on this account's data store.
    func hasActiveDownload(for accountId: UUID) -> Bool {
        downloads.values.contains { $0.accountId == accountId }
    }

    /// When an open panel last handed files to this webview.
    func lastOpenPanel(for webView: WKWebView) -> Date? {
        lastOpenPanelAt[webView]
    }

    /// Ends the sign-in this webview was running — once, whichever way it ends.
    ///
    /// Two endings reach here. The webview settles on an app surface
    /// (`didFinish`), or Google closes its own popup once auth is done, the
    /// `window.opener` pattern OAuth flows use (`webViewDidClose`). Only the
    /// first was handled, so a popup Google closed itself vanished tidily while
    /// the owning tab sat on the signed-out page — the original bug, minus the
    /// stray window. `sawSignIn.remove` reports membership exactly once, so
    /// whichever ending arrives first wins and the other is a no-op.
    private func completeSignIn(for webView: WKWebView) {
        // Whatever else happens, the sign-in is over: nothing has any further
        // business leaving Google in this webview.
        escorts.removeValue(forKey: webView)
        guard sawSignIn.remove(webView) else { return }
        let accountId = webView.configuration.websiteDataStore.identifier

        // Never tear a webview down from inside its own navigation callback.
        DispatchQueue.main.async { [weak self, weak webView] in
            guard let self else { return }
            // A no-op unless this webview is a popup — an in-place sign-in has
            // no window to close.
            if let webView { self.closePopup(hosting: webView) }
            if let accountId { self.onSignInCompleted?(accountId) }
        }
    }

    /// KTD8: macOS may reclaim a background account's WebContent process under
    /// memory pressure. Reload so notifications and unread polling resume
    /// instead of dying silently — but a page that keeps crashing gets a few
    /// attempts, not an endless reload loop.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard crashThrottle.shouldReload(ObjectIdentifier(webView)) else {
            // The host, never the whole URL: a Gmail tab's address carries the
            // id of the thread that is open in it, and this line goes to the
            // unified log where anything on this Mac can read it. Which of the
            // two surfaces died is the diagnostic; which message was on screen
            // is nobody's business.
            Log.error(
                "web content process kept terminating for \(webView.url?.host ?? "an unloaded page")"
                + "; not reloading again until the tab is selected or reloaded by hand"
            )
            // Remembered rather than abandoned: the throttle exists to stop a
            // reload loop, not to retire the tab for the rest of the session.
            stalled.insert(webView)
            return
        }
        webView.reload()
    }

    /// How a webview is actually brought back — which is not always `reload()`.
    enum Recovery: Equatable {
        /// The webview has a page. Reloading it is the retry.
        case reload
        /// It never got one. `reload()` on a webview whose `url` is `nil` does
        /// nothing at all, so the tab that crashed on its very first load — the
        /// only tab that reaches the throttle before committing anything —
        /// stayed blank while the one recovery it gets was consumed. Re-navigate
        /// to the view's own entry point instead, the same way the initial load
        /// does.
        case load(URL)
        /// No page and nowhere to go. Nothing may be consumed for this.
        case impossible
    }

    /// Pure, so the "reload() on a blank webview" rule is covered by a test
    /// rather than by a webview that has to crash first.
    static func recovery(currentURL: URL?, baseURL: URL?) -> Recovery {
        if currentURL != nil { return .reload }
        guard let baseURL else { return .impossible }
        return .load(baseURL)
    }

    /// Which web view ⌘R acts on: the key window's own, whatever that window
    /// is. A popup brings its own web view and has no entry point to fall back
    /// to; the main window's is the selected tab's, which does.
    ///
    /// Generic over the web view so the routing rule is testable without
    /// standing up WebKit.
    static func reloadTarget<View: AnyObject>(
        keyWindowWebView: View?,
        selectedTab: (webView: View, baseURL: URL)?
    ) -> (webView: View, baseURL: URL?)? {
        if let keyWindowWebView { return (keyWindowWebView, nil) }
        guard let selectedTab else { return nil }
        return (selectedTab.webView, selectedTab.baseURL)
    }

    /// Gives a webview the throttle gave up on another chance, and says whether
    /// there was anything to recover. Driven by the user bringing the tab up,
    /// so the retry rate is bounded by them rather than by the crashing page.
    ///
    /// `baseURL` is the view's own entry point, needed because a webview that
    /// crashed before committing anything has no URL to reload.
    @discardableResult
    func recoverIfStalled(_ webView: WKWebView, baseURL: URL?) -> Bool {
        guard stalled.contains(webView) else { return false }

        let action = Self.recovery(currentURL: webView.url, baseURL: baseURL)
        // The stall token is the tab's one way back. Spending it on a recovery
        // that cannot happen leaves the tab blank for the rest of the session.
        guard action != .impossible else { return false }

        stalled.remove(webView)
        crashThrottle.forget(ObjectIdentifier(webView))
        perform(action, on: webView)
        return true
    }

    /// Reloads a webview the user asked for by hand, re-navigating rather than
    /// calling `reload()` on one that never loaded a page.
    func reload(_ webView: WKWebView, baseURL: URL?) {
        clearCrashThrottle(for: webView)
        perform(Self.recovery(currentURL: webView.url, baseURL: baseURL), on: webView)
    }

    private func perform(_ action: Recovery, on webView: WKWebView) {
        switch action {
        case .reload: webView.reload()
        case .load(let url): webView.load(URLRequest(url: url))
        case .impossible: break
        }
    }

    /// Wipes the crash record for a webview the user has explicitly reloaded,
    /// so a deliberate retry always starts from a full burst.
    func clearCrashThrottle(for webView: WKWebView) {
        crashThrottle.forget(ObjectIdentifier(webView))
        stalled.remove(webView)
    }

    // MARK: - WebViewDiscarding

    /// The throttle and the provenance set are keyed by object identity, and
    /// the allocator reuses addresses: a webview dropped by
    /// `AccountSession.syncEnabledViews` (Mail switched off, then on again)
    /// would otherwise hand its exhausted crash budget to the fresh webview
    /// that lands at the same address.
    func webViewWasDiscarded(_ webView: WKWebView) {
        crashThrottle.forget(ObjectIdentifier(webView))
        stalled.remove(webView)
        sawSignIn.remove(webView)
        escorts.removeValue(forKey: webView)
        landings.removeValue(forKey: webView)
        bounces.removeValue(forKey: webView)
        lastOpenPanelAt.removeValue(forKey: webView)
        onWebViewDiscarded?(webView)
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // A blank or scriptable target (window.open() then location=…,
        // about:blank, blob:) has no external destination and must open in-app;
        // Google's sign-in relies on exactly that.
        if let requested = navigationAction.request.url, !requested.absoluteString.isEmpty {
            switch LinkRouter.destination(for: requested) {
            case .openExternally(let url):
                // A `window.open` has no navigation action of its own to read a
                // modifier from, so it follows the setting alone. The opener is
                // the webview whose account the link belongs to.
                openExternally(url, from: webView)
                return nil
            case .compose(let mailto):
                mailtoHandler?(mailto)
                return nil
            case .refuse:
                // `window.open("file:///…")` gets no window, and no window is
                // left behind empty either.
                Log.info("refused to open a window on a local file")
                return nil
            case .download:
                // Falls through to a popup on purpose. `window.open(fileURL)`
                // has to get a window back — a page that branches on a null
                // result does nothing at all and says nothing — and the
                // navigation inside it turns into a download, which then closes
                // the window that never had anything to show (`adopt`).
                break
            case .allowInApp:
                // A clicked "Sign in" on a signed-out Google page belongs to
                // the tab, not to a window of its own: run the whole flow
                // in-place so the user ends up signed in where they were
                // looking. Returning nil without loading would swallow the
                // click and look like a dead button.
                if AuthSurface.shouldLoadInOpener(
                    requested: requested,
                    openerURL: webView.url,
                    isLinkActivated: navigationAction.navigationType == .linkActivated
                ) {
                    webView.load(URLRequest(url: requested))
                    return nil
                }
            }
        }
        return presentPopup(configuration: configuration, windowFeatures: windowFeatures)
    }

    func webViewDidClose(_ webView: WKWebView) {
        // Google closing its own sign-in popup is the auth finishing just as
        // much as landing on the inbox is; the owning tab has to be told either
        // way. One-shot, so this cannot double up with the `didFinish` path.
        completeSignIn(for: webView)
        closePopup(hosting: webView)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        completionHandler(alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil)
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard panel.runModal() == .OK else {
            completionHandler(nil)
            return
        }
        // Files really went to the page, so something may now be uploading out
        // of it. The recycler leaves this webview alone for ten minutes.
        lastOpenPanelAt[webView] = Date()
        completionHandler(panel.urls)
    }

    // MARK: - Popups

    /// The popup webview *must* be built from the configuration WebKit passed
    /// in — any other instance raises `NSInternalInconsistencyException`. That
    /// configuration already carries the account's data store, so a sign-in or
    /// print popup keeps the session.
    private func presentPopup(configuration: WKWebViewConfiguration, windowFeatures: WKWindowFeatures) -> WKWebView {
        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.customUserAgent = WebViewFactory.userAgent
        popup.navigationDelegate = self
        popup.uiDelegate = self

        let width = windowFeatures.width?.doubleValue ?? 720
        let height = windowFeatures.height?.doubleValue ?? 640
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: max(width, 480), height: max(height, 480)),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        // `popupWindows` is the only owner; letting AppKit release the window
        // on a titlebar close would over-release it.
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = popup
        // Closing from the titlebar never reaches `webViewDidClose` — only a
        // page calling window.close() does — so the window itself has to say
        // when it goes, or its entry (and the webview under it) is retained
        // for the rest of the session.
        window.delegate = self
        presentPopupWindow(window)

        popupWindows[ObjectIdentifier(popup)] = Popup(
            window: window,
            accountId: configuration.websiteDataStore.identifier
        )
        return popup
    }

    /// Closes every popup running on this account's data store. WebKit refuses
    /// to delete a store that is still in use, so account removal has to take
    /// the account's popups down before `destroyDataStore`.
    func closePopups(for accountId: UUID) {
        for (key, popup) in popupWindows where popup.accountId == accountId {
            popupWindows[key] = nil
            dismiss(popup.window)
        }
    }

    /// The web view a popup window of ours is hosting, if this is one of ours.
    ///
    /// ⌘R needs it: routing "Reload Tab" through the main window's selected tab
    /// meant a Docs, print or sign-in popup could never be reloaded, and
    /// pressing ⌘R while one was focused silently reloaded a window the user
    /// was not even looking at.
    func popupWebView(in window: NSWindow?) -> WKWebView? {
        guard let window, popupWindows.values.contains(where: { $0.window === window }) else { return nil }
        return window.contentView as? WKWebView
    }

    private func closePopup(hosting webView: WKWebView) {
        closePopup(ObjectIdentifier(webView))
    }

    private func closePopup(_ key: ObjectIdentifier) {
        guard let popup = popupWindows.removeValue(forKey: key) else { return }
        dismiss(popup.window)
    }

    /// Drops the popup's webview before the window goes, so nothing keeps the
    /// account's data store alive.
    private func dismiss(_ window: NSWindow) {
        detachContent(of: window)
        window.close()
    }

    private func detachContent(of window: NSWindow) {
        if let popup = window.contentView as? WKWebView {
            popup.stopLoading()
            popup.navigationDelegate = nil
            popup.uiDelegate = nil
            // The single place every per-webview record is forgotten, so no
            // popup teardown path can leave one behind.
            webViewWasDiscarded(popup)
        }
        window.contentView = nil
    }

    /// A titlebar close never goes through `dismiss`, so the webview has to be
    /// released here too — otherwise a hand-closed popup keeps loading on the
    /// account's data store, which is exactly what blocks `destroyDataStore`.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        for (key, popup) in popupWindows where popup.window === window {
            popupWindows[key] = nil
        }
        detachContent(of: window)
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let directory = settings.downloadDirectory
        do {
            let destination = try Self.downloadDestination(suggestedFilename: suggestedFilename, in: directory)
            destinations[ObjectIdentifier(download)] = destination
            completionHandler(destination)
        } catch {
            // B5: the failure is shown and the download stops, instead of
            // WebKit being handed a path it cannot write.
            //
            // Remembered, because refusing the destination makes WebKit fail
            // the download a moment later and the user would be told twice
            // about one click.
            refused.insert(ObjectIdentifier(download))
            Self.reportUnwritableDownloadFolder(directory, error: error)
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        downloads[key] = nil
        // A download can finish in the same turn a cancel was asked for, so
        // both bookkeeping sets are cleared here too rather than only on the
        // failure path — otherwise one entry per race outlives the process.
        refused.remove(key)
        cancelledByApp.remove(key)
        guard let destination = destinations.removeValue(forKey: key) else { return }
        announce(destination)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        downloads[key] = nil
        let name = destinations.removeValue(forKey: key)?.lastPathComponent
        Log.error(Self.downloadFailureLine(filename: name, error: error))

        // Already reported, in the words that actually name the cause.
        guard refused.remove(key) == nil else { return }
        guard Self.shouldReportFailure(error, cancelledByApp: cancelledByApp.remove(key) != nil) else { return }
        Self.reportDownloadFailed(filename: name, error: error)
    }

    /// What a failed download says in the log — and it never says the name.
    ///
    /// A downloaded attachment's filename is mail content: it is what a person
    /// wrote on a contract, an invoice, an X-ray. `os_log` messages are
    /// world-readable on this Mac and survive in the unified log for days, so a
    /// name interpolated into one leaves the app's own privacy boundary behind
    /// for anything that runs `log show`. What a person debugging this actually
    /// needs is the *shape*, which is also the shape the bug had: an extension
    /// and a byte count. See `LinkRouter.maxFilenameBytes`.
    ///
    /// The dialog is the opposite case and keeps the real name: it is shown to
    /// the one person who is owed it, and it goes nowhere else.
    ///
    /// The domain and code go in rather than `localizedDescription`, for the same
    /// reason: a Cocoa file error spells the filename out in its own message,
    /// and a URL error carries the failing URL — which on this path is an
    /// attachment endpoint, ids and all. `NSURLErrorDomain -999` is the fact
    /// worth having, and it carries nothing.
    static func downloadFailureLine(filename: String?, error: Error) -> String {
        let error = error as NSError
        return "download failed (\(redactedName(filename))): \(error.domain) \(error.code)"
    }

    /// A download name reduced to what a diagnostic needs and nothing a person
    /// wrote.
    static func redactedName(_ filename: String?) -> String {
        guard let filename, !filename.isEmpty else { return "no destination yet" }
        let ext = (filename as NSString).pathExtension.lowercased()
        return (ext.isEmpty ? "no extension" : ".\(ext)") + ", \(filename.utf8.count) bytes"
    }

    /// Whether a failed download is worth putting in front of the user.
    ///
    /// The subtlety that cost the owner a file: WebKit reports a destination it
    /// *could not write* as `NSURLErrorCancelled (-999)` — the same code the
    /// app's own `cancel()` produces. Reading the code alone therefore swallowed
    /// exactly the failures that most need saying: a name too long for the
    /// filesystem produced no file, no dialog and no clue, and looked from the
    /// outside like the user changing their mind.
    ///
    /// So a cancellation is *remembered* rather than inferred. MailSpace has no
    /// UI that cancels a download; the only cancellation it can vouch for is its
    /// own, when an account is removed out from under one. `NSUserCancelledError`
    /// stays trusted because it is unambiguous — something asked a person and
    /// they said no. Everything else is a failure and is reported.
    static func shouldReportFailure(_ error: Error, cancelledByApp: Bool) -> Bool {
        if cancelledByApp { return false }
        let error = error as NSError
        return !(error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
    }

    /// G4. What happens the moment a download lands.
    private func announce(_ destination: URL) {
        switch settings.downloadFinishedAction {
        case .notify:
            notifyDownloadFinished?(destination)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        case .open:
            NSWorkspace.shared.open(destination)
        case .nothing:
            break
        }
    }

    /// A download that started and then died. Silent before this: the only
    /// record was a `Log.error` line on a stderr that a Dock-launched app does
    /// not have, so a dropped connection or a refused write left the user with
    /// a click that did nothing and nothing to read anywhere.
    private static func reportDownloadFailed(filename: String?, error: Error) {
        reportFailure(
            filename.map { "MailSpace could not finish downloading “\($0)”" }
                ?? "MailSpace could not finish a download",
            "\(error.localizedDescription)\n\n"
                + "Nothing was saved. Try the download again; if it keeps failing, "
                + "open the message in your browser."
        )
    }

    private static func reportUnwritableDownloadFolder(_ directory: URL, error: Error) {
        Log.error("download folder \(directory.path) is not writable: \(error.localizedDescription)")
        reportFailure(
            "MailSpace cannot save downloads to “\(directory.lastPathComponent)”",
            "\(directory.path)\n\n\(error.localizedDescription)\n\n"
                + "The download was stopped rather than left to disappear. "
                + "Pick another folder in Settings ▸ General."
        )
    }

    /// Cancels every download still running on this account's data store.
    ///
    /// A download in flight holds the store exactly as a webview does, and
    /// nothing used to take it down: "click a Gmail attachment, then remove the
    /// account" deleted the account row while `remove(forIdentifier:)` kept
    /// failing, so the Google session stayed on disk — under a dialog that had
    /// just promised it was deleted.
    func cancelDownloads(for accountId: UUID) {
        for (key, active) in downloads where active.accountId == accountId {
            downloads[key] = nil
            destinations[key] = nil
            // Written down before the call, because the failure callback it
            // provokes cannot tell this apart from a write that failed: WebKit
            // reports both as `NSURLErrorCancelled`.
            cancelledByApp.insert(key)
            active.download.cancel { _ in }
        }
    }
}
