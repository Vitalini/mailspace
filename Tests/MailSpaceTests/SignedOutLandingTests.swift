import WebKit
import XCTest
@testable import MailSpace

/// A signed-out tab's own load that Google bounces to a marketing page ends on
/// Google's sign-in page inside the tab, instead of in the browser with the tab
/// left white.
///
/// The chains replayed here are the ones measured on a bare webview with an
/// empty data store (2026-12-11): every hop after the first is a server
/// redirect, `navigationType == .other`.
final class SignedOutLandingTests: XCTestCase {
    private func url(_ string: String) -> URL {
        guard let url = URL(string: string) else {
            XCTFail("not a URL: \(string)")
            return URL(string: "https://example.com")!
        }
        return url
    }

    /// Replays a tab the way `NavigationPolicy` drives it: `navigate` for every
    /// main-frame navigation (`decidePolicyFor`), `started` when WebKit starts
    /// the provisional navigation, `committed` when the chain commits.
    private struct Tab {
        let view: AccountView
        var state = SignedOutLanding.State()
        var now = Date(timeIntervalSinceReferenceDate: 0)

        init(_ view: AccountView) { self.view = view }

        mutating func navigate(to url: URL, type: WKNavigationType = .other) -> SignedOutLanding.Step {
            let routed = LinkRouter.destination(for: url, isMainFrameTarget: true, isSSOEscorted: false)
            return SignedOutLanding.decide(&state, requested: url, navigationType: type, view: view, routed: routed, now: now)
        }

        mutating func wait(_ seconds: TimeInterval) {
            now += seconds
        }

        mutating func started() {
            SignedOutLanding.started(&state)
        }

        mutating func committed(at url: URL) {
            SignedOutLanding.committed(&state, at: url, view: view)
        }

        /// A whole load: the first request, then each server redirect, stopping
        /// at the first hop that does not stay in the tab; else it commits on
        /// the last hop.
        mutating func load(_ urls: [URL], firstType: WKNavigationType = .other) -> SignedOutLanding.Step {
            var step = SignedOutLanding.Step.route(.allowInApp)
            for (index, hop) in urls.enumerated() {
                step = navigate(to: hop, type: index == 0 ? firstType : .other)
                guard step == .route(.allowInApp) else { return step }
                if index == 0 { started() }
            }
            if let last = urls.last { committed(at: last) }
            return step
        }
    }

    private var calendarSignIn: URL { SignedOutLanding.signInURL(for: .calendar) }
    private var mailSignIn: URL { SignedOutLanding.signInURL(for: .mail) }

    // MARK: - The sign-in URL

    /// The exact URLs measured to land on `accounts.google.com/v3/signin/identifier`.
    func testSignInURLsAreGooglesInteractiveSignInContinuingToTheView() {
        XCTAssertEqual(
            SignedOutLanding.signInURL(for: .calendar).absoluteString,
            "https://accounts.google.com/ServiceLogin?service=cl"
                + "&continue=https%3A%2F%2Fcalendar.google.com%2Fcalendar%2Fu%2F0%2Fr"
        )
        XCTAssertEqual(
            SignedOutLanding.signInURL(for: .mail).absoluteString,
            "https://accounts.google.com/ServiceLogin?service=mail"
                + "&continue=https%3A%2F%2Fmail.google.com%2Fmail%2Fu%2F0%2F"
        )
        for view in AccountView.allCases {
            let signIn = SignedOutLanding.signInURL(for: view)
            XCTAssertEqual(AuthSurface.classify(signIn), .signIn)
            XCTAssertEqual(LinkRouter.destination(for: signIn), .allowInApp)
            let items = URLComponents(url: signIn, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(items.first { $0.name == "continue" }?.value, view.url.absoluteString)
            XCTAssertFalse(items.contains { $0.name == "passive" }, "passive sign-in is what bounces")
        }
    }

    // MARK: - The bounce

    /// THE regression: a fresh Calendar tab, measured 2026-12-11. The marketing
    /// page used to go to the browser and the tab stayed white.
    func testCalendarBounceToTheWorkspaceMarketingPageLoadsSignInInTheTab() {
        var tab = Tab(.calendar)
        let step = tab.load([
            url("https://calendar.google.com/calendar/u/0/r"),
            url("https://accounts.google.com/ServiceLogin?service=cl&passive=1209600&continue=https://calendar.google.com/calendar/u/0/r"),
            url("https://workspace.google.com/intl/en-US/products/calendar/")
        ])
        XCTAssertEqual(step, .rescue(calendarSignIn))
    }

    /// The same bounce for Mail, to each landing page Gmail has used: through
    /// `ServiceLogin`, and straight from the Gmail host.
    func testMailBounceToAGmailMarketingPageLoadsSignInInTheTab() {
        let landings = [
            "https://www.google.com/gmail/about/",
            "https://workspace.google.com/intl/en-US/gmail/",
            "https://workspace.google.com/intl/de/gmail/"
        ]
        for landing in landings {
            var viaServiceLogin = Tab(.mail)
            XCTAssertEqual(viaServiceLogin.load([
                url("https://mail.google.com/mail/u/0/"),
                url("https://accounts.google.com/ServiceLogin?service=mail&passive=1209600"),
                url(landing)
            ]), .rescue(mailSignIn), landing)

            var direct = Tab(.mail)
            XCTAssertEqual(direct.load([
                url("https://mail.google.com/mail/u/0/"),
                url(landing)
            ]), .rescue(mailSignIn), landing)
        }
    }

    /// The signed-out page re-navigating itself to the sign-in chain after it
    /// committed — an expired session — is the tab's own load too.
    func testABounceFromAScriptedSignInHopIsRescued() {
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/")]), .route(.allowInApp))
        XCTAssertEqual(tab.load([
            url("https://accounts.google.com/ServiceLogin?service=mail&passive=true"),
            url("https://www.google.com/gmail/about/")
        ]), .rescue(mailSignIn))
    }

    /// The rescue ends the chain it cancelled, and its own load is a chain of
    /// its own that stays in the tab.
    func testTheRescueItselfStaysInTheTab() {
        var tab = Tab(.calendar)
        _ = tab.load([
            url("https://calendar.google.com/calendar/u/0/r"),
            url("https://workspace.google.com/intl/en-US/products/calendar/")
        ])
        XCTAssertNil(tab.state.chain)
        XCTAssertEqual(tab.load([
            calendarSignIn,
            url("https://accounts.google.com/v3/signin/identifier?continue=https://calendar.google.com/calendar/u/0/r")
        ]), .route(.allowInApp))
    }

    // MARK: - The bound

    /// One rescue per load attempt: if Google bounces the rescue too, the tab
    /// gets today's behaviour rather than a loop.
    func testABouncedRescueFallsBackToTheBrowser() {
        let landing = url("https://workspace.google.com/intl/en-US/products/calendar/")
        var tab = Tab(.calendar)
        XCTAssertEqual(tab.load([url("https://calendar.google.com/calendar/u/0/r"), landing]), .rescue(calendarSignIn))
        XCTAssertEqual(tab.load([calendarSignIn, landing]), .route(.openExternally(landing)))
        // The sign-in page committing in between does not hand out another.
        XCTAssertEqual(tab.load([url("https://accounts.google.com/v3/signin/identifier")]), .route(.allowInApp))
        XCTAssertEqual(tab.load([url("https://accounts.google.com/ServiceLogin"), landing]), .route(.openExternally(landing)))
    }

    /// A server redirect never re-arms the rescue, even one back through the
    /// view's own surface — that is what makes a redirect loop impossible.
    func testARedirectBackThroughTheSurfaceDoesNotReArm() {
        let landing = url("https://workspace.google.com/intl/en-US/products/calendar/")
        var tab = Tab(.calendar)
        XCTAssertEqual(tab.load([url("https://calendar.google.com/calendar/u/0/r"), landing]), .rescue(calendarSignIn))
        XCTAssertEqual(tab.load([
            calendarSignIn,
            url("https://calendar.google.com/calendar/u/0/r"),
            url("https://accounts.google.com/ServiceLogin?passive=1"),
            landing
        ]), .route(.openExternally(landing)))
    }

    /// The next load attempt — the app's own load of the view, a recycle, the
    /// "click to sign in" re-navigation — gets a rescue again.
    func testTheNextLoadOfTheViewGetsANewRescue() {
        let landing = url("https://www.google.com/gmail/about/")
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .rescue(mailSignIn))
        XCTAssertEqual(tab.load([mailSignIn, landing]), .route(.openExternally(landing)))
        tab.wait(SignedOutLanding.rescueSpacing)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .rescue(mailSignIn))
    }

    /// A sign-in that started on a sign-in step and ended on the view's
    /// surface is a load that worked, so a later expiry gets its rescue.
    func testSigningInAfterARescueReArmsIt() {
        let landing = url("https://www.google.com/gmail/about/")
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .rescue(mailSignIn))
        XCTAssertEqual(tab.load([mailSignIn, url("https://accounts.google.com/v3/signin/identifier")]), .route(.allowInApp))
        XCTAssertEqual(tab.load([
            url("https://accounts.google.com/v3/signin/challenge/pwd"),
            url("https://mail.google.com/mail/u/0/")
        ]), .route(.allowInApp))
        XCTAssertFalse(tab.state.spent)
        tab.wait(SignedOutLanding.rescueSpacing)
        XCTAssertEqual(tab.load([
            url("https://accounts.google.com/ServiceLogin?service=mail&passive=true"),
            landing
        ]), .rescue(mailSignIn))
    }

    /// A Google that commits the signed-in surface and bounces again each
    /// time re-arms the rescue every cycle; the spacing keeps that from
    /// spinning (review 2026-12-11).
    func testARescueReArmedWithinTheSpacingFallsBackToTheBrowser() {
        let landing = url("https://www.google.com/gmail/about/")
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .rescue(mailSignIn))
        tab.wait(5)
        XCTAssertEqual(tab.load([mailSignIn, url("https://mail.google.com/mail/u/0/")]), .route(.allowInApp))
        XCTAssertFalse(tab.state.spent)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .route(.openExternally(landing)))
        tab.wait(SignedOutLanding.rescueSpacing)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/"), landing]), .rescue(mailSignIn))
    }

    // MARK: - Chains WebKit started

    /// The app's own `load` is `.other` too, so one decided while a chain is
    /// in flight looks like a redirect. If WebKit starts it, it is a chain of
    /// its own, and its bounce is rescued (review 2026-12-11).
    func testALoadDecidedDuringAChainStartsItsOwnChainWhenWebKitStartsIt() {
        let landing = url("https://www.google.com/gmail/about/")
        var tab = Tab(.mail)
        XCTAssertEqual(tab.navigate(to: url("https://accounts.google.com/v3/signin/identifier")), .route(.allowInApp))
        tab.started()
        XCTAssertEqual(tab.navigate(to: url("https://mail.google.com/mail/u/0/")), .route(.allowInApp))
        tab.started()
        XCTAssertEqual(tab.state.chain?.start, url("https://mail.google.com/mail/u/0/"))
        XCTAssertEqual(tab.navigate(to: landing), .rescue(mailSignIn))
    }

    /// decide, start, rescue, the bounce's `102`, the rescue load's own
    /// failures, commit: only the bounce's own cancellation is swallowed
    /// (measured order, `nav-probe` 2026-12-11).
    func testOnlyTheCancelledBouncesOwnCancellationIsSwallowed() {
        let bounce = NSObject(), rescueLoad = NSObject()
        var mark = SignedOutLanding.Bounce<NSObject>()
        mark.started(bounce)
        mark.rescued()
        // Another failure first does not use the mark up.
        XCTAssertFalse(mark.swallows(rescueLoad, isPolicyCancellation: false))
        XCTAssertTrue(mark.swallows(bounce, isPolicyCancellation: true))
        mark.started(rescueLoad)
        // The rescue load's own policy cancellation (a hand-off) reaches the recycler.
        XCTAssertFalse(mark.swallows(rescueLoad, isPolicyCancellation: true))
        XCTAssertFalse(mark.swallows(bounce, isPolicyCancellation: true), "consumed once")
        XCTAssertFalse(mark.swallows(nil, isPolicyCancellation: true))

        // A real failure of the bounce is forwarded, and ends the mark.
        var failing = SignedOutLanding.Bounce<NSObject>()
        failing.started(bounce)
        failing.rescued()
        XCTAssertFalse(failing.swallows(bounce, isPolicyCancellation: false))
        XCTAssertNil(failing.cancelled)

        // No rescue, nothing swallowed.
        var idle = SignedOutLanding.Bounce<NSObject>()
        idle.started(bounce)
        XCTAssertFalse(idle.swallows(bounce, isPolicyCancellation: true))
    }

    /// A same-document navigation is decided but never starts, commits or
    /// fails (measured 2026-12-11). It must not leave a chain that a later
    /// scripted navigation passes for a redirect of.
    func testASameDocumentNavigationOnTheSurfaceLeavesNoChainBehind() {
        for type in [WKNavigationType.other, .linkActivated] {
            var tab = Tab(.mail)
            XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/")]), .route(.allowInApp))
            XCTAssertEqual(tab.navigate(to: url("https://mail.google.com/mail/u/0/#inbox"), type: type), .route(.allowInApp))
            XCTAssertNil(tab.state.chain)
            for link in ["https://docs.google.com/document/d/abc/edit", "https://myaccount.google.com/"] {
                let target = url(link)
                XCTAssertEqual(tab.navigate(to: target), .route(.openExternally(target)), link)
            }
        }
    }

    /// A redirect continues only a chain WebKit started; a decided navigation
    /// that never started is not one.
    func testARedirectContinuesOnlyAStartedChain() {
        let landing = url("https://workspace.google.com/intl/en-US/products/calendar/")
        var unstarted = Tab(.calendar)
        XCTAssertEqual(unstarted.navigate(to: url("https://calendar.google.com/calendar/u/0/r")), .route(.allowInApp))
        XCTAssertEqual(unstarted.navigate(to: landing), .route(.openExternally(landing)))

        var started = Tab(.calendar)
        XCTAssertEqual(started.navigate(to: url("https://calendar.google.com/calendar/u/0/r")), .route(.allowInApp))
        started.started()
        XCTAssertEqual(started.navigate(to: landing), .rescue(calendarSignIn))
    }

    // MARK: - Unchanged

    /// A Google link clicked on a signed-in surface is the browser's, whatever
    /// it redirects through.
    func testAClickedGoogleLinkOnASignedInSurfaceStillLeaves() {
        var tab = Tab(.calendar)
        XCTAssertEqual(tab.load([url("https://calendar.google.com/calendar/u/0/r")]), .route(.allowInApp))
        for link in [
            "https://docs.google.com/document/d/abc/edit",
            "https://meet.google.com/abc-defg-hij",
            "https://drive.google.com/file/d/abc/view",
            "https://maps.google.com/?q=Kyiv",
            "https://workspace.google.com/intl/en-US/products/calendar/"
        ] {
            let target = url(link)
            XCTAssertEqual(tab.navigate(to: target, type: .linkActivated), .route(.openExternally(target)), link)
        }
        let wrapped = url("https://www.google.com/url?q=https://docs.google.com/document/d/abc/edit")
        XCTAssertEqual(
            tab.navigate(to: wrapped, type: .linkActivated),
            .route(.openExternally(url("https://docs.google.com/document/d/abc/edit")))
        )
        // A click that goes through the sign-in chain on its way out.
        XCTAssertEqual(tab.navigate(to: url("https://accounts.google.com/ServiceLogin?continue=https://myaccount.google.com/"),
                                    type: .linkActivated), .route(.allowInApp))
        tab.started()
        let account = url("https://myaccount.google.com/")
        XCTAssertEqual(tab.navigate(to: account), .route(.openExternally(account)))
    }

    /// A clicked link on the signed-out page itself is the browser's too.
    func testAClickedLinkOnTheSignInPageLeaves() {
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://accounts.google.com/v3/signin/identifier")]), .route(.allowInApp))
        let help = url("https://support.google.com/accounts/answer/1")
        XCTAssertEqual(tab.navigate(to: help, type: .linkActivated), .route(.openExternally(help)))
    }

    /// A page the signed-in surface navigates to by script, without going
    /// through its own surface or the sign-in chain, is not a bounce.
    func testAScriptedNavigationFromTheSurfaceToAGooglePageStillLeaves() {
        var tab = Tab(.mail)
        XCTAssertEqual(tab.load([url("https://mail.google.com/mail/u/0/")]), .route(.allowInApp))
        let page = url("https://www.google.com/gmail/about/")
        XCTAssertEqual(tab.navigate(to: page), .route(.openExternally(page)))
    }

    /// Only a Google page is a signed-out landing. A foreign host is the
    /// browser's (or `SSOEscort`'s), never a reason to load sign-in.
    func testAForeignLandingIsNotRescued() {
        var tab = Tab(.calendar)
        let foreign = url("https://example.com/")
        XCTAssertEqual(tab.load([url("https://calendar.google.com/calendar/u/0/r"), foreign]), .route(.openExternally(foreign)))
    }

    /// Every other routing outcome passes through untouched and ends the chain
    /// when it cancels the navigation.
    func testOtherDestinationsPassThrough() {
        var tab = Tab(.mail)
        let mailto = url("mailto:someone@example.com")
        XCTAssertEqual(tab.navigate(to: url("https://mail.google.com/mail/u/0/")), .route(.allowInApp))
        XCTAssertEqual(tab.navigate(to: mailto, type: .linkActivated), .route(.compose(mailto)))
        XCTAssertNil(tab.state.chain)
        let file = url("file:///tmp/x.pdf")
        XCTAssertEqual(tab.navigate(to: file), .route(.refuse))
        XCTAssertNil(tab.state.chain)
    }
}
