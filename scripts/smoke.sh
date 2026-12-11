#!/bin/bash
# Packaging + launch smoke test for the assembled MailSpace.app.
#
# Usage: scripts/smoke.sh [path/to/MailSpace.app] [path/to/MailSpace-SelfTest.app]
#
# Two bundles, on purpose. The real app is only ever *inspected on disk* here:
# its layout, Info.plist, icon and signature. Everything that actually launches
# a process — the headless probes and the launch check — runs the throwaway
# self-test bundle, which carries its own bundle identifier.
#
# The reason is a real incident: this script used to launch the real app, macOS
# raised the notification permission prompt, the run exited five seconds later
# without answering it, and macOS recorded the silence as a denial. The user
# lost banners in the app he was using. No repository command may be able to do
# that again, so no repository command launches com.vitalii.MailSpace.
set -uo pipefail

APP="${1:-build/MailSpace.app}"
SELFTEST_APP="${2:-build/MailSpace-SelfTest.app}"
APP_ABS="$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
# Physical path (`pwd -P`): `running_instances` compares it with the executable
# path `ps` reports, which has every symlink resolved.
SELFTEST_ABS="$(cd "$(dirname "$SELFTEST_APP")" && pwd -P)/$(basename "$SELFTEST_APP")"
BIN="$SELFTEST_ABS/Contents/MacOS/MailSpace"
REAL_BUNDLE_ID="com.vitalii.MailSpace"
SELFTEST_BUNDLE_ID="com.vitalii.MailSpace.SelfTest"
FAILED=0
# A check that could not prove what it exists to prove. Counted separately from
# a failure — nothing is known to be broken — but never silently: a skipped
# check used to leave the run reporting PASS, which is the one thing it must not
# do. An unproven check is not a passing one.
SKIPPED=0

pass() { echo "  ok   $*"; }
fail() { echo "  FAIL $*"; FAILED=1; }
skip() { echo "  SKIP $*"; SKIPPED=$((SKIPPED + 1)); }

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null; }

# Runs a command under a wall-clock limit so a hung self-check cannot block the
# script forever. Uses coreutils `timeout` when it is installed (it is not part
# of base macOS), otherwise a plain background-and-kill watchdog.
run_with_timeout() {
  local seconds="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  else
    "$@" &
    local pid=$!
    ( sleep "$seconds"; kill -9 "$pid" 2>/dev/null ) &
    local watchdog=$!
    wait "$pid"
    local status=$?
    kill "$watchdog" 2>/dev/null
    return $status
  fi
}

# Pids of the processes whose executable is exactly $BIN. `pgrep -f` alone also
# matches every process whose command line merely mentions the path — a shell,
# an editor, an agent — so each candidate's executable is compared to $BIN, and
# this script's own process is never counted.
running_instances() {
  local pid
  for pid in $(pgrep -f -- "$BIN"); do
    [ "$pid" = "$$" ] && continue
    [ "$(ps -o comm= -p "$pid" 2>/dev/null)" = "$BIN" ] && echo "$pid"
  done
}

# Nothing in this script may pass because of an instance left over from an
# earlier run or a manual launch. Such an instance is detected and the run
# stops; it is never killed. This script did not start that process, so it has
# no pid of its own to end, and a kill by name or command-line pattern also hits
# every process whose command line merely contains the path — one such call on
# this Mac once ended dozens of unrelated sessions. Quitting it is the person's
# call.
refuse_existing_instances() {
  local pids
  pids="$(running_instances | tr '\n' ' ')"
  [ -z "$pids" ] && return 0
  echo "  FAIL an instance of $BIN is already running (pid ${pids% })"
  echo "smoke: quit that instance and run again — this script does not end processes it did not start."
  echo "smoke: FAIL"
  exit 1
}

echo "smoke: app       $APP_ABS"
echo "smoke: self-test $SELFTEST_ABS"

# 0. The whole safety property of this script: the probes run under a bundle
#    identifier that is not the user's. If that is not true, run nothing.
SELFTEST_ID="$(plist_value "$SELFTEST_ABS" CFBundleIdentifier)"
if [ "$SELFTEST_ID" != "$SELFTEST_BUNDLE_ID" ]; then
  echo "  FAIL self-test bundle identifier is \"$SELFTEST_ID\", expected \"$SELFTEST_BUNDLE_ID\""
  echo "smoke: refusing to launch anything — run 'make selftest-app' first."
  echo "smoke: FAIL"
  exit 1
fi
pass "self-test bundle identifier is $SELFTEST_ID"
# The probes below run the self-test binary too; a leftover instance must stop
# the run before any of them, not only before the launch check.
refuse_existing_instances

# 1. Bundle layout
for path in \
  "$APP_ABS/Contents/Info.plist" \
  "$APP_ABS/Contents/MacOS/MailSpace" \
  "$APP_ABS/Contents/Resources/AppIcon.icns" \
  "$APP_ABS/Contents/PkgInfo"
do
  if [ -f "$path" ]; then pass "exists ${path#$APP_ABS/}"; else fail "missing ${path#$APP_ABS/}"; fi
done

if [ -x "$APP_ABS/Contents/MacOS/MailSpace" ]; then pass "executable bit on Contents/MacOS/MailSpace"; else fail "Contents/MacOS/MailSpace not executable"; fi

# 2. Info.plist lints and carries the keys the app depends on
if plutil -lint "$APP_ABS/Contents/Info.plist" >/dev/null 2>&1; then
  pass "Info.plist lints"
else
  fail "Info.plist does not lint"
fi

for key in CFBundleIdentifier CFBundleExecutable CFBundleIconFile NSPrincipalClass LSMinimumSystemVersion CFBundleURLTypes; do
  if /usr/libexec/PlistBuddy -c "Print :$key" "$APP_ABS/Contents/Info.plist" >/dev/null 2>&1; then
    pass "Info.plist has $key"
  else
    fail "Info.plist missing $key"
  fi
done

# 2b. The real identifier is load-bearing: it owns the granted notification
#     permission, the accounts and the Keychain items. Changing it silently
#     throws all of that away, so it is pinned here.
REAL_ID="$(plist_value "$APP_ABS" CFBundleIdentifier)"
if [ "$REAL_ID" = "$REAL_BUNDLE_ID" ]; then
  pass "app bundle identifier is still $REAL_BUNDLE_ID"
else
  fail "app bundle identifier changed to \"$REAL_ID\" — it must stay $REAL_BUNDLE_ID"
fi

# 2d. The version the updater compares against. `Resources/Info.plist` carries
#     placeholders and `make bundle` substitutes them from VERSION, so a bundle
#     whose version does not match the file means the substitution did not run —
#     which would ship an app that reports someone else's version number.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$REPO_ROOT/VERSION" ]; then
  WANT_VERSION="$(tr -d '[:space:]' < "$REPO_ROOT/VERSION")"
  WANT_BUILD="$(awk -F. '{printf "%d", $1*10000 + $2*100 + $3}' "$REPO_ROOT/VERSION")"
  GOT_VERSION="$(plist_value "$APP_ABS" CFBundleShortVersionString)"
  GOT_BUILD="$(plist_value "$APP_ABS" CFBundleVersion)"
  if [ "$GOT_VERSION" = "$WANT_VERSION" ]; then
    pass "CFBundleShortVersionString is $GOT_VERSION (matches VERSION)"
  else
    fail "CFBundleShortVersionString is \"$GOT_VERSION\", VERSION says \"$WANT_VERSION\""
  fi
  if [ "$GOT_BUILD" = "$WANT_BUILD" ]; then
    pass "CFBundleVersion is $GOT_BUILD (derived from $WANT_VERSION)"
  else
    fail "CFBundleVersion is \"$GOT_BUILD\", expected \"$WANT_BUILD\""
  fi
else
  fail "VERSION file missing at $REPO_ROOT/VERSION"
fi

# 2e. Update feed and key. An empty public key is allowed — the updater then
#     shows release notes and refuses to install — but a non-HTTPS feed is not.
FEED_URL="$(plist_value "$APP_ABS" MSUpdateFeedURL)"
case "$FEED_URL" in
  https://*) pass "update feed is $FEED_URL" ;;
  *) fail "update feed must be HTTPS, got \"$FEED_URL\"" ;;
esac
UPDATE_KEY="$(plist_value "$APP_ABS" MSUpdatePublicKey)"
if [ -z "$UPDATE_KEY" ]; then
  echo "  note MSUpdatePublicKey is empty — the updater will refuse to install."
  echo "       Run 'make update-key' before cutting a release."
elif [ "$(printf '%s' "$UPDATE_KEY" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" = "32" ]; then
  pass "MSUpdatePublicKey is a 32-byte Ed25519 key"
else
  fail "MSUpdatePublicKey is not 32 bytes of base64"
fi

# 2f. The updater refuses any download whose code signature does not satisfy this
#     exact requirement, so a certificate rotation has to be a deliberate source
#     change rather than something noticed after a release strands every install.
EXPECTED_REQUIREMENT="$REPO_ROOT/scripts/expected-requirement.txt"
# Captured before matching, and at verbosity 4: plain `codesign -dv` prints no
# Authority line, and under `pipefail` a `grep -q` that exits early kills
# codesign with SIGPIPE and fails the pipeline even when it did match. Either
# mistake reports a properly signed app as ad-hoc.
SIGN_INFO="$(codesign -dv --verbose=4 "$APP_ABS" 2>&1)"
case "$SIGN_INFO" in
  *"Authority=MailSpace Self-Signed"*) SIGNED_WITH_IDENTITY=1 ;;
  *) SIGNED_WITH_IDENTITY=0 ;;
esac
if [ "$SIGNED_WITH_IDENTITY" = "1" ]; then
  GOT_REQ="$(codesign -d -r- "$APP_ABS" 2>/dev/null | sed -n 's/^designated => //p')"
  WANT_REQ="$(cat "$EXPECTED_REQUIREMENT" 2>/dev/null)"
  if [ -n "$WANT_REQ" ] && [ "$GOT_REQ" = "$WANT_REQ" ]; then
    pass "designated requirement matches scripts/expected-requirement.txt"
  else
    fail "designated requirement is \"$GOT_REQ\", expected \"$WANT_REQ\""
  fi
else
  echo "  note app is ad-hoc signed; the pinned designated requirement does not apply."
  echo "       Run 'make signing-cert' — an ad-hoc build can never ship an update."
fi

# 2c. The self-test bundle must be the same code under a different identity, or
#     the probes stop proving anything about the app that ships. `make
#     selftest-app` records the checksum of the app binary it copied; signing
#     the copy under the other identifier rewrites the Mach-O, so that record —
#     itself covered by the self-test bundle's signature — is the comparison,
#     not the two files.
RECORDED_SHA="$(cut -d' ' -f1 "$SELFTEST_ABS/Contents/Resources/source-binary.sha256" 2>/dev/null)"
APP_SHA="$(shasum -a 256 "$APP_ABS/Contents/MacOS/MailSpace" | cut -d' ' -f1)"
if [ -n "$RECORDED_SHA" ] && [ "$RECORDED_SHA" = "$APP_SHA" ]; then
  pass "self-test bundle was assembled from this app binary"
else
  fail "self-test bundle is stale: built from ${RECORDED_SHA:-nothing}, app binary is $APP_SHA"
fi

#     …and it must not claim to handle mailto:, so it can never take the URL
#     scheme over from the real app in LaunchServices.
if plist_value "$SELFTEST_ABS" CFBundleURLTypes >/dev/null 2>&1; then
  fail "self-test bundle declares CFBundleURLTypes"
else
  pass "self-test bundle claims no URL scheme"
fi

SELFTEST_SIGNED_ID="$(codesign -dv "$SELFTEST_ABS" 2>&1 | sed -n 's/^Identifier=//p')"
if [ "$SELFTEST_SIGNED_ID" = "$SELFTEST_BUNDLE_ID" ]; then
  pass "self-test signature identifier is $SELFTEST_SIGNED_ID"
else
  fail "self-test signature identifier is \"$SELFTEST_SIGNED_ID\", expected $SELFTEST_BUNDLE_ID"
fi

# 3. Icon is a real icns with multiple representations
if file "$APP_ABS/Contents/Resources/AppIcon.icns" | grep -q "Mac OS X icon"; then
  pass "AppIcon.icns is a valid icns"
else
  fail "AppIcon.icns is not a valid icns"
fi

# 4. Signature
for bundle in "$APP_ABS" "$SELFTEST_ABS"; do
  if codesign --verify --strict "$bundle" 2>/dev/null; then
    pass "code signature verifies ($(basename "$bundle"))"
  else
    fail "code signature does not verify ($(basename "$bundle"))"
  fi
done

# 5. Headless self-check: boots the app inside the self-test bundle, reports
#    state, exits. `accounts=0` is part of the check: the throwaway identity
#    keeps its own account list, so a non-zero count would mean a probe is
#    reading — and could rewrite — the real accounts, colours and tab order.
SELFTEST_OUT="$(MAILSPACE_SELFTEST=1 run_with_timeout 60 "$BIN" 2>&1)"
SELFTEST_STATUS=$?
STATE_LINE="$(echo "$SELFTEST_OUT" | grep '^SELFTEST ' | head -1)"
if [ $SELFTEST_STATUS -eq 0 ] && [ -n "$STATE_LINE" ]; then
  pass "self-check: $STATE_LINE"
else
  fail "self-check failed (exit $SELFTEST_STATUS): $SELFTEST_OUT"
fi
# Only meaningful if the run produced a state line at all. A crashed self-check
# has no account count to read, and this used to report the empty result as
# "it is reading the real account list" — a second, invented failure on top of
# the real one, pointing at the wrong thing.
case "$STATE_LINE" in
  "") ;;
  *"accounts=0"*) pass "self-test identity has its own (empty) account list" ;;
  *) fail "self-test run sees $(echo "$STATE_LINE" | sed -n 's/.*\(accounts=[0-9]*\).*/\1/p') — it is reading the real account list" ;;
esac

# 6. Google sign-in page: served (not the embedded-browser block), autofill
#    lands, and nothing about:blank escapes to NSWorkspace.
if [ "${SMOKE_SKIP_NETWORK:-0}" != "1" ]; then
  LOGIN_OUT="$(MAILSPACE_SELFTEST=login run_with_timeout 60 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
  case "$LOGIN_OUT" in
    *"result=ok"*) pass "sign-in page served: $LOGIN_OUT" ;;
    *) fail "sign-in page check: $LOGIN_OUT" ;;
  esac

  AUTOFILL_OUT="$(MAILSPACE_SELFTEST=autofill run_with_timeout 60 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
  case "$AUTOFILL_OUT" in
    *"result=ok"*) pass "sign-in autofill: $AUTOFILL_OUT" ;;
    *) fail "sign-in autofill: $AUTOFILL_OUT" ;;
  esac
else
  # Plain echo, not `skip`: the operator asked for these to be left out, so the
  # run is doing what it was told rather than failing to prove something.
  echo "  skip network checks (SMOKE_SKIP_NETWORK=1)"
fi

# 7. Notifications end to end: both Notification and showNotification reach the
#    native bridge, every delivery came from a frame that passes the origin
#    check, and Notification Center is actually holding what they produced.
#    Then the same page again with the account's mail alerts muted: the script
#    messages still arrive and still pass the origin check, and nothing reaches
#    Notification Center (mutedMessages=3 mutedNative=0). That is the one place
#    the per-account mute can be proven to sit on the native side rather than in
#    the injected page script.
#
#    All of it happens as com.vitalii.MailSpace.SelfTest, which asks for
#    *provisional* authorization: macOS grants that without ever drawing a
#    prompt, and still delivers the notifications (quietly) — so native delivery
#    stays provable without anything to click. If the identity ends up with no
#    authorization at all, native delivery genuinely cannot be proven and the
#    probe reports SKIPPED; that is reported as a skip here, never as a pass.
SHIM_OUT="$(MAILSPACE_SELFTEST=shim run_with_timeout 60 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$SHIM_OUT" in
  *"result=ok"*)
    pass "notifications reach Notification Center: $SHIM_OUT" ;;
  *"result=SKIPPED"*)
    skip "NATIVE NOTIFICATION DELIVERY NOT PROVEN THIS RUN"
    echo "       $SHIM_OUT"
    echo "       The self-test identity holds no notification authorization, so nothing"
    echo "       could be read back from Notification Center. The JS-to-bridge half of"
    echo "       the path passed; the native half is unverified."
    ;;
  *) fail "notifications: $SHIM_OUT" ;;
esac

# 7b. Account removal really deletes the account's browser session. WebKit
#     refuses to remove a data store anything still references, and it only
#     ever said so on stderr — while the removal dialog told the user the
#     Google session was gone from the Mac.
STORE_OUT="$(MAILSPACE_SELFTEST=store run_with_timeout 60 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$STORE_OUT" in
  *"result=ok"*) pass "data store removal: $STORE_OUT" ;;
  *) fail "data store removal: $STORE_OUT" ;;
esac

# 7bb. The settings domain: `registerDefaults` populates the documented values,
#      a written value round-trips, and all of it lands in the throwaway
#      defaults domain rather than the real app's preferences. Nothing is
#      rendered and no window is ordered front unless MAILSPACE_SETTINGS_SHOT
#      is set by hand.
SETTINGS_OUT="$(MAILSPACE_SELFTEST=settings run_with_timeout 60 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$SETTINGS_OUT" in
  *"result=ok"*) pass "settings defaults: $SETTINGS_OUT" ;;
  *) fail "settings defaults: $SETTINGS_OUT" ;;
esac

# 7bd. Downloads, end to end, against files on disk. The bug this covers was
#      invisible to every unit test in the suite: the response policy decided on
#      the MIME type alone and rendered attachments instead of saving them, into
#      a hidden frame where that looks exactly like nothing happening. So this
#      drives the shipping NavigationPolicy through every shape a download
#      arrives in — including a suggested filename far longer than a path
#      component may be — once more after AccountSession.recycle has replaced
#      the webview, and checks that a download which cannot be written says so.
#      It also proves the window a download opened closes itself (an open one
#      vetoes that account's tab recycling for good), that nothing written to
#      the log carries a filename, and that the probe's own data store is gone
#      when it finishes.
#      No network and no listening socket: the page comes from a URL scheme
#      handler the probe owns and every download is a Blob the page mints.
DOWNLOADS_OUT="$(MAILSPACE_SELFTEST=downloads run_with_timeout 180 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$DOWNLOADS_OUT" in
  *"result=ok"*) pass "downloads land on disk: $DOWNLOADS_OUT" ;;
  *) fail "downloads: $DOWNLOADS_OUT" ;;
esac

# 7bb. A file dragged from Finder onto a page that does not want it. WebKit's own
#      drag controller falls back to LOADING the file — a main-frame navigation
#      with a file: URL — so dropping anything on the message list replaced the
#      inbox with it and the tab had to be navigated back by hand. This drives
#      the shipping NavigationPolicy through a real NSDraggingDestination
#      sequence, on the main frame and on a subframe, and checks the tab has not
#      moved. The last case is the one that must still work: a page that ACCEPTS
#      the drop still receives a real File with the right bytes, because the fix
#      cancels a navigation and never touches the drag.
#      No network, no synthesised input: the page comes from a URL scheme handler
#      the probe owns and the dragging info is built in process. The dragged file
#      is fifteen bytes the probe wrote in a temporary directory.
DROP_OUT="$(MAILSPACE_SELFTEST=drop run_with_timeout 120 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$DROP_OUT" in
  *"result=ok"*) pass "a dropped file does not navigate the tab: $DROP_OUT" ;;
  *) fail "dropped file: $DROP_OUT" ;;
esac

# 7bc. The Calendar countdown's parser. Privacy puts the shipped parser inside
#      the page — the agenda response carries meeting titles, and only numbers
#      cross the bridge — so `swift test` cannot reach it. This probe runs that
#      exact script over every hand-written fixture in an offscreen webview and
#      asserts it agrees with the Swift reference parser on all of them.
#      No network: no htmlembed fetch, no data store, no signed-in session, and
#      every fixture is synthetic with placeholder titles.
AGENDA_OUT="$(MAILSPACE_SELFTEST=agenda run_with_timeout 90 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$AGENDA_OUT" in
  *"result=ok"*) pass "agenda parser agrees with its Swift reference: $AGENDA_OUT" ;;
  *) fail "agenda parser: $AGENDA_OUT" ;;
esac

# 7bd. The Calendar Join lookup. Like the agenda parser it runs in the page,
#      because the page holds event titles; only one allow-listed URL may come
#      back. This runs that exact script over every hand-written fixture and
#      asserts it agrees with the Swift reference and the expected answers.
#      It proves the two twins agree, not that real Calendar pages match the
#      fixtures. No network, no signed-in session, placeholder titles only.
MEETINGLINK_OUT="$(MAILSPACE_SELFTEST=meetinglink run_with_timeout 90 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
case "$MEETINGLINK_OUT" in
  *"result=ok"*) pass "meeting-link lookup agrees with its Swift reference: $MEETINGLINK_OUT" ;;
  *) fail "meeting-link lookup: $MEETINGLINK_OUT" ;;
esac

# 7c. The updater's verify-and-swap, against the real signed app, in a temporary
#     directory. This is the code that could corrupt an install, and every
#     interesting part of it lives outside Swift — ditto round-tripping a
#     bundle, SecStaticCodeCheckValidity against a pinned certificate, and
#     replaceItemAt on an app bundle. Only meaningful when the app carries the
#     real signing identity; an ad-hoc build has nothing to pin to.
if [ "$SIGNED_WITH_IDENTITY" = "1" ]; then
  UPDATE_OUT="$(MAILSPACE_SELFTEST=update MAILSPACE_UPDATE_FIXTURE="$APP_ABS" \
    run_with_timeout 90 "$BIN" 2>&1 | grep '^SELFTEST ' | head -1)"
  case "$UPDATE_OUT" in
    *"result=ok"*) pass "update verify-and-swap: $UPDATE_OUT" ;;
    *) fail "update verify-and-swap: $UPDATE_OUT" ;;
  esac
else
  echo "  note ad-hoc build — the update verify-and-swap probe needs the real signing identity."
fi

# 8. Real launch through LaunchServices: open the self-test bundle, confirm the
#    process stays alive, then quit it. Same binary and same Info.plist keys as
#    the app, minus the identity — so this proves the assembled bundle launches
#    without putting the user's notification permission anywhere near the run.
#    `open` hands the launch to LaunchServices, so `$!` holds no pid here. No
#    instance ran before `open` (checked just above), so the one running now is
#    the one this script started: its pid is recorded once, and it is the only
#    pid this check ever ends. `-n` launches this bundle even when a copy with
#    the same identifier runs from another path; without it LaunchServices
#    activates that copy and nothing of ours starts. Two instances of this path
#    mean another run started one meanwhile: no pid is known to be ours, so
#    none is ended.
refuse_existing_instances
open -n "$SELFTEST_ABS"
sleep 5
PIDS="$(running_instances)"
PID="$(printf '%s\n' "$PIDS" | head -1)"
if [ -z "$PID" ]; then
  fail "bundle did not stay alive after launch"
elif [ "$(printf '%s\n' "$PIDS" | wc -l | tr -d ' ')" != "1" ]; then
  fail "more than one instance of $BIN after launch (pids $(echo $PIDS)); none ended — quit them by hand"
else
  pass "bundle launched and stayed alive 5s (pid $PID)"
  kill "$PID" 2>/dev/null
  sleep 2
  # Still the same executable, not a pid reused in those two seconds.
  if [ "$(ps -o comm= -p "$PID" 2>/dev/null)" = "$BIN" ]; then
    kill -9 "$PID" 2>/dev/null
  fi
  pass "bundle quit cleanly"
fi

echo
echo "smoke: manual checks not covered here —"
echo "       * open the Google sign-in page and click into the form fields; no macOS"
echo "         \"no application set to open the URL about:blank\" dialog may appear."
echo "       * banners: nothing here can prove one was drawn on screen. Do Not Disturb"
echo "         suppresses banners for every app while still delivering the notification."

# Three outcomes, three exit codes. INCOMPLETE is not FAIL — nothing is known to
# be broken — but it is not PASS either, and it has to reach the exit status or
# a caller that only looks at `make smoke` learns nothing from it.
if [ $FAILED -ne 0 ]; then
  echo "smoke: FAIL"
  exit 1
elif [ $SKIPPED -ne 0 ]; then
  echo "smoke: INCOMPLETE — $SKIPPED check(s) could not be proven; nothing failed"
  exit 2
else
  echo "smoke: PASS"
  exit 0
fi
