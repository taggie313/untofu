#!/usr/bin/env bash
# Regression tests for untofu.
#
#   ./scripts/selftest.sh                 resolution tests only (needs network)
#   ./scripts/selftest.sh --with-keynote  also runs the full Keynote end-to-end
#
# The Keynote test drives Keynote via AppleScript and needs Automation
# permission. It authors a deck in a font installed nowhere, reopens it in a
# fresh Keynote, and checks what Keynote actually embedded when it exports —
# the only test that exercises the sandboxed-client path that motivates this
# whole tool. It will not run while Keynote is open, uses a state directory of
# its own, and closes no document it did not create.

set -uo pipefail
set +m   # no job-control chatter when the test daemon is killed
cd "$(dirname "$0")/.."

BIN=./.build/debug/untofu
CACHE="$HOME/Library/Application Support/untofu"
PASS=0; FAIL=0

# Several sections wipe the cache directory, and the user's preferences live in
# it — which choices they made about update checks, which fonts they asked never
# to hear about again. Running the tests must not quietly reset those.
# The Homebrew-managed agent shares every state file this suite manipulates, and
# it is not necessarily the build under test — during a version bump it is the
# PREVIOUS one, which will happily discard a record it does not understand and
# rewrite its own. That produced four failures that had nothing to do with the
# code being tested. Stop it for the duration and put it back on the way out.
# One run at a time. Every run backs up the real state directory at the start and
# puts it back at the end, so two that overlap restore each other's half-finished
# test state over the user's real files — and two agents answering the same font
# requests make both sets of results meaningless. Not hypothetical: two sessions
# sharing this checkout were both running it.
RUNLOCK="$HOME/Library/Application Support/untofu-selftest.lock"
if ! mkdir "$RUNLOCK" 2>/dev/null; then
  OWNER=$(cat "$RUNLOCK/pid" 2>/dev/null)
  if [ -n "$OWNER" ] && kill -0 "$OWNER" 2>/dev/null; then
    echo "another selftest run (pid $OWNER) is in progress; refusing to overlap it."
    exit 3
  fi
  rm -rf "$RUNLOCK"; mkdir "$RUNLOCK" || exit 3     # left behind by a run that died
fi
echo $$ > "$RUNLOCK/pid"

BREW_SVC_WAS_RUNNING=0
if brew services list 2>/dev/null | grep -qE '^untofu +started'; then
  BREW_SVC_WAS_RUNNING=1
  brew services stop untofu >/dev/null 2>&1
  sleep 1
fi

# The permission-gated walk is pointed at two directories of our own for the
# whole run: one served in place, like Downloads, and one served from a private
# copy, like another application's container. The suite used to plant its
# fixtures in the real ~/Downloads and let `folders --rescan` walk Office's real
# group container, which was tolerable while macOS answered that with a prompt.
# On 27.2 it does not prompt: it records a denial against whatever application
# ran the tests. Nothing below may reach the real folders.
TESTSTASH=$(mktemp -d)
mkdir -p "$TESTSTASH/container" "$TESTSTASH/folder"
export UNTOFU_TEST_STASHES="$TESTSTASH"

STATE_BACKUP=$(mktemp -d)
for f in preferences.json local-index.json index.json negative.json stats.json; do
  [ -f "$CACHE/$f" ] && cp "$CACHE/$f" "$STATE_BACKUP/$f"
done
# The private copies of fonts taken from another application's container. The
# record names these paths, and only a foreground rescan can make them again, so
# wiping the cache without putting them back leaves the record pointing at
# nothing — the same shape of damage as losing the fetched fonts below.
[ -d "$CACHE/staged" ] && cp -a "$CACHE/staged" "$STATE_BACKUP/staged" 2>/dev/null
# The fetched fonts themselves, not just the index naming them. Several sections
# `rm -rf "$CACHE"` for a clean slate, which is right for the test and wrong for
# whoever owns the machine: a few runs quietly emptied the real cache to zero
# faces, and restoring only the index would leave it pointing at absent files.
[ -d "$CACHE/fonts" ] && cp -a "$CACHE/fonts" "$STATE_BACKUP/fonts" 2>/dev/null
# local-index.json matters as much as preferences.json: it is the record of the
# permission-gated stashes, which only a deliberate `untofu folders --rescan`
# can rebuild. Losing it leaves the agent quietly serving 544 faces instead of
# 581 while the settings still say those folders are included — which is exactly
# what happened after each release run before this.
restore_all() {
  [ "$BREW_SVC_WAS_RUNNING" = "1" ] && brew services start untofu >/dev/null 2>&1
  rm -rf "$RUNLOCK"
  return 0
}

# The user's own fetched fonts: the index and the files it names, restored
# together so neither is put back without the other.
restore_cache() {
  mkdir -p "$CACHE"
  for f in index.json negative.json stats.json; do
    [ -f "$STATE_BACKUP/$f" ] && cp "$STATE_BACKUP/$f" "$CACHE/$f"
  done
  if [ -d "$STATE_BACKUP/fonts" ]; then
    mkdir -p "$CACHE/fonts"
    cp -a "$STATE_BACKUP/fonts/." "$CACHE/fonts/" 2>/dev/null
  fi
  # Replaced whole, not merged: whatever the tests staged is not the user's.
  rm -rf "$CACHE/staged"
  [ -d "$STATE_BACKUP/staged" ] && cp -a "$STATE_BACKUP/staged" "$CACHE/staged" 2>/dev/null
  # A test makes this unreadable on purpose; never leave it that way.
  chmod 755 "$TESTSTASH" 2>/dev/null
  rm -rf "$TESTSTASH"
  return 0
}

restore_prefs() {
  for f in preferences.json local-index.json; do
    [ -f "$STATE_BACKUP/$f" ] && mkdir -p "$CACHE" && cp "$STATE_BACKUP/$f" "$CACHE/$f"
  done
  # Putting the files back is not enough. A running agent holds its index in
  # memory, and the tests will have signalled it to reload at a moment when the
  # cache was wiped — leaving it serving a degraded index, from a record that is
  # now correct again, until something else happens to signal it. Observed after
  # a release: the record held its 13 gated entries and `untofu status` computed
  # 581, while the agent went on serving 544 and gated fonts substituted.
  pkill -HUP -u "$(id -u)" -f 'untofu run' 2>/dev/null
  # The install-failure test makes the fonts directory read-only to provoke a
  # failed adopt(). Interrupted between the two chmods it would leave the user's
  # cache unwritable and the agent unable to store anything it fetches, so the
  # restore belongs here, where it runs however the suite ends.
  [ -d "$CACHE/fonts" ] && chmod 755 "$CACHE/fonts" 2>/dev/null
  pkill -f 'untofu-selftest-fake' 2>/dev/null
  return 0
}
trap 'restore_prefs; restore_cache; restore_all' EXIT

ok()   { echo "  PASS  $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }
check(){ if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected '$2', got '$1')"; fi; }

# A tiny CoreText client, so the suite can drive real font requests through a
# running agent rather than only calling the CLI (which bypasses Provider).
SCRATCH_PROBE="$(mktemp -d)/ctprobe"
cat > "${SCRATCH_PROBE}.swift" <<'PROBE'
import CoreText
import Foundation
let wanted = CommandLine.arguments.dropFirst().first ?? ""
// What came back, not what was asked for: the name of the face CoreText settled
// on and the file it is reading. A substitute shows up here as Helvetica.
let font = CTFontCreateWithName(wanted as CFString, 24, nil)
let file = (CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL)?.path ?? "-"
print("\(CTFontCopyPostScriptName(font) as String)\t\(file)")
PROBE
swiftc -O "${SCRATCH_PROBE}.swift" -o "$SCRATCH_PROBE" 2>/dev/null

echo "building..."
swift build >/dev/null 2>&1 || { echo "build failed"; exit 1; }

echo
echo "== hook availability =="
if $BIN status | grep -q '^hook:       available'; then
  ok "CoreText font-request hook is available"
else
  echo "  SKIP  hook unavailable — Apple has likely removed the deprecated API."
  echo "        Everything below would fail for that reason alone."
  exit 2
fi

# Half these tests fetch from google/fonts through GitHub's API, which allows 60
# requests an hour unauthenticated — and a couple of full runs will exhaust it.
# Without this check that shows up as nine unrelated-looking failures in three
# sections, which is a bad half hour. Say it once, at the top, instead.
REMAINING=$(curl -s ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
  https://api.github.com/rate_limit 2>/dev/null |
  sed -n 's/.*"remaining"[ :]*\([0-9]*\).*/\1/p' | head -1)
if [ -n "$REMAINING" ] && [ "$REMAINING" -lt 25 ] 2>/dev/null; then
  echo
  echo "  !! GitHub API budget is down to $REMAINING requests."
  echo "     Every fetch test below will fail, and none of it will be untofu's"
  echo "     fault. Wait for the hourly reset, or:"
  echo "       export GITHUB_TOKEN=\$(gh auth token)"
  echo
fi

echo
echo "== resolution =="
rm -rf "$CACHE"

$BIN fetch RalewayRoman-Regular >/dev/null 2>&1
check "$($BIN list | grep -c 'ralewayroman-regular')" "1" "resolves RalewayRoman-Regular (strips the Roman grouping token)"
check "$($BIN list | grep -c 'ralewayroman-bold')"    "1" "indexes sibling weights from one download"
check "$($BIN list | grep -c '  raleway-regular')"    "1" "also indexes the synthesized Raleway-Regular alias"

# Lora's variable instances omit postScriptNameID, so it only works if the
# verifier synthesizes Family-Style names. This is a real regression that shipped
# broken once.
$BIN fetch Lora-Bold >/dev/null 2>&1
check "$($BIN list | grep -c 'lora-bold')" "1" "resolves a weight whose font omits instance PostScript names"

# PowerPoint asks for theme fonts as a bare family with no style. Matching only
# PostScript names rejects the very file that satisfies the request.
$BIN fetch Roboto >/dev/null 2>&1
check "$($BIN list | grep -cE '^  roboto  ->')" "1" "resolves a bare family name with no style"

if $BIN fetch ZZNotARealFont-Regular >/dev/null 2>&1; then
  bad "declines a name that does not exist"
else
  ok "declines a name that does not exist"
fi

# Opening any Office document asks for these. They must cost nothing and stay
# silent rather than nagging about fonts the user cannot obtain.
if $BIN fetch Calibri-Bold >/dev/null 2>&1; then
  bad "declines a known proprietary family"
else
  ok "declines a known proprietary family"
fi
check "$($BIN list | grep -c 'calibri')" "0" "proprietary family is never cached"

echo
echo "== classification =="
# The whole reason this section exists: opening a PowerPoint deck asks for both
# "Aptos" and "Aptos Display". The first matched the proprietary set and was
# dropped silently, as intended. The second slugged to "aptosdisplay", missed the
# set by one word, went to the network and popped a dialog telling the user to go
# buy a font. Every sub-family escaped the same way.
proprietary(){ $BIN explain "$1" | grep -c '^proprietary: yes'; }
for name in "Aptos Display" "Aptos Narrow" "AptosSerif-Bold" "Segoe UI Semibold" \
            "Cambria Math" "Arial Unicode MS"; do
  check "$(proprietary "$name")" "1" "suppresses the sub-family '$name'"
done

check "$(proprietary 'Playfair Display')" "0" "does not suppress an ordinary two-word family"

# Reported from the wild, 2026-09 to 2026-12: names asked for by Electron apps
# and Gemini that nobody publishes, each of which produced a dialog. Literal
# slugs, so they hold with no catalogue on disk.
for name in "Gadugi" "ZWAdobeF" "KACSTOffice" "Slack-Lato" "Google Symbols" "Bahnschrift"; do
  check "$(proprietary "$name")" "1" "suppresses the never-fetchable '$name'"
done
check "$(proprietary 'Lato')" "0" "but not Lato, which Slack-Lato is a rename of"


# The catalogue veto. "Courier Prime" is a genuine Google family that starts with
# a proprietary one, so it is the case a naive prefix match gets wrong. Planted
# rather than downloaded: the assertion is about the veto, not about GitHub being
# reachable, and the real catalogue is wiped by the rm -rf above anyway.
FAMILIES="$CACHE/families.json"
mkdir -p "$CACHE"
# The timestamp is not read back: the veto deliberately ignores the freshness
# check so it can never trigger a network fetch of its own.
echo '{"fetched":0,"slugs":["courierprime","playfairdisplay","librebaskerville","msmadi"]}' > "$FAMILIES"
check "$(proprietary 'Courier Prime')"     "0" "catalogue vetoes suppression of Courier Prime"
check "$(proprietary 'Libre Baskerville')" "0" "catalogue vetoes suppression of Libre Baskerville"
check "$(proprietary 'Aptos Display')"     "1" "a sub-family the catalogue lacks is still suppressed"

# Reported from the wild against 0.4.3/0.4.4: Microsoft ships icon and symbol
# faces that arrive as ordinary font requests and are the opposite of fetchable.
# Each produced a dialog telling the user to go and buy an icon font. These need
# the catalogue present, because all but one are caught by the whole-word rule
# rather than by a literal slug — which is exactly the fail-open behaviour
# asserted below.
for name in "HoloLens MDL2 Assets" "MS Outlook" "MS Reference Specialty" "MS PGothic"; do
  check "$(proprietary "$name")" "1" "suppresses the symbol font '$name'"
done
# "ms" is in the set as a bare vendor prefix, so the catalogue veto is the only
# thing standing between Google's "Ms Madi" and being silently unfetchable.
check "$(proprietary 'Ms Madi')" "0" "catalogue veto protects Ms Madi from the 'ms' prefix"

# A cold install has no catalogue to consult. Suppressing on a guess would
# silently disable the one thing this tool does, so the word rule stands down —
# except for the handful of sub-families named outright in the set.
rm -f "$FAMILIES"
check "$(proprietary 'Courier Prime')" "0" "with no catalogue, does not suppress Courier Prime either"
check "$(proprietary 'Aptos Display')" "1" "with no catalogue, still suppresses Aptos Display"
# ...but a name caught only by the whole-word rule is NOT suppressed without a
# catalogue to veto against. Deliberate: a spurious dialog is noise, a spurious
# suppression silently disables the tool. Asserted so the trade-off is visible.
check "$(proprietary 'MS Outlook')" "0" "with no catalogue, the word rule stands down for MS Outlook"
check "$(proprietary 'MS Reference Specialty')" "1" "but a literal slug is suppressed regardless"

echo
echo "== request budget =="
# Sibling faces of one family each re-listed the same directory. Lato ships 18
# static files, so four faces genuinely need four downloads — but they were also
# making four listing requests for `ofl/lato`, out of an unauthenticated
# allowance of sixty an hour. Counted against a local server so this is exact
# and needs no network.
COUNTER="$CACHE/.counting_github.py"
cat > "$COUNTER" <<'PYEOF'
import sys, json, http.server, threading, signal
PORT = int(sys.argv[1]); COUNT = {'n': 0}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if '/contents/' in self.path:
            COUNT['n'] += 1; body = json.dumps([]).encode(); self.send_response(200)
        else:
            body = b'{}'; self.send_response(404)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def log_message(self,*a): pass
srv = http.server.HTTPServer(('127.0.0.1', PORT), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
def dump(*a):
    print(COUNT['n'], flush=True); srv.shutdown(); sys.exit(0)
signal.signal(signal.SIGTERM, dump)
signal.pause()
PYEOF
# A catalogue on disk, so `scan` does not go to the network for it and only the
# directory listings reach the counter.
python3 -c "
import json,os,time
# Dates encode as seconds since 2001, and knownFamilySlugs() treats anything
# older than a week as stale. A zero here read as the year 2001, so the
# catalogue was refetched from the stub, came back empty, and scan gave up
# before making a single listing request — which the first version of this
# test then scored as a pass.
json.dump({'fetched': time.time() - 978307200, 'slugs': ['zilla']},
          open(os.path.expanduser('$CACHE/families.json'),'w'))"
BUDGETDOC="$CACHE/.budget.pptx"
python3 -c "
import zipfile
names = ' '.join(f'<a:latin typeface=\"Zilla-{w}\"/>' for w in ('Regular','Bold','Black'))
with zipfile.ZipFile('$BUDGETDOC','w') as z:
    z.writestr('[Content_Types].xml','<?xml version=\"1.0\"?><Types/>')
    z.writestr('ppt/slides/slide1.xml', '<?xml version=\"1.0\"?><p:sld>' + names + '</p:sld>')"
python3 "$COUNTER" 8843 > "$CACHE/.count.txt" 2>/dev/null &
COUNTPID=$!
sleep 1
UNTOFU_GITHUB_API=http://127.0.0.1:8843 $BIN scan "$BUDGETDOC" >/dev/null 2>&1
kill -TERM $COUNTPID 2>/dev/null; wait $COUNTPID 2>/dev/null
sleep 1
BUDGET_REQUESTS=$(cat "$CACHE/.count.txt" 2>/dev/null | tr -d ' \n')
# Three faces x three license directories is nine without the memo; one
# family's worth is three. The lower bound matters as much as the upper one:
# zero means the scan never got as far as a listing, and the first version of
# this test scored exactly that as a pass.
check "$([ -n "$BUDGET_REQUESTS" ] && [ "$BUDGET_REQUESTS" -ge 1 ] \
      && [ "$BUDGET_REQUESTS" -le 4 ] && echo 1 || echo 0)" "1" \
      "three faces of one family cost one family's worth of listings (got ${BUDGET_REQUESTS:-none})"
rm -f "$COUNTER" "$BUDGETDOC" "$CACHE/.count.txt"

echo
echo "== hostile input =="
# The agent parses font files it did not write — from ~/Downloads, from Office
# and Adobe directories, and from google/fonts. A hang there is not a crash in
# one document: the index refresh never finishes and every application on the
# machine quietly loses local font serving.
#
# A 'ttcf' header's face count is an unvalidated u32. Every read inside the loop
# was bounds-checked and returned nil past the end, which made it look safe, but
# the LOOP still ran once per claimed face. Twelve bytes claiming 4,294,967,295
# faces hung the parser for over thirty seconds before being killed.
# This section runs before the local-fonts one, so ask for ourselves rather than
# relying on a variable that is set later — `set -u` makes that fatal.
restore_prefs
# Safe to turn on unasked: with UNTOFU_TEST_STASHES set this walks our own two
# directories and nothing of the user's. Their setting is restored on the way out.
$BIN folders --allow >/dev/null 2>&1
if [ "$($BIN folders | grep -c '^Also searched')" = "1" ]; then
  # Warm the snapshot FIRST, so the timed run parses the hostile file and
  # almost nothing else. Without this the measurement is dominated by a cold
  # 1.35 GB walk — which is real work, unrelated to the claim, and made the
  # ceiling a test of how busy the machine happened to be.
  $BIN folders --rescan >/dev/null 2>&1
  HOSTILE="$TESTSTASH/folder/untofu-selftest-hostile.ttc"
  python3 -c "
import struct
open('$HOSTILE','wb').write(b'ttcf' + struct.pack('>I',0x00010000) + struct.pack('>I',0xFFFFFFFF))"
  perl -e 'alarm 60; exec @ARGV' $BIN folders --rescan >/dev/null 2>&1
  check "$?" "0" "a font collection claiming four billion faces does not hang the parser"
  rm -f "$HOSTILE"

  # A zip bomb. `untofu scan` unzips whatever it is handed, and deflate reaches
  # about 1000:1, so a small archive decompresses to whatever its author chose.
  # Before the ceiling this drove peak memory to 1.04 GB for a 2 MB input, and
  # the reporter measured over 6 GB for a 3 MB one.
  BOMB="$CACHE/.bomb.pptx"
  python3 -c "
import zipfile
with zipfile.ZipFile('$BOMB','w',zipfile.ZIP_DEFLATED) as z:
    z.writestr('[Content_Types].xml','<?xml version=\"1.0\"?><Types/>')
    z.writestr('ppt/slides/slide1.xml', b'\0' * (512*1024*1024))"
  perl -e 'alarm 60; exec @ARGV' $BIN scan "$BOMB" --dry-run >/dev/null 2>&1
  check "$?" "0" "a 512 MB zip bomb is cut off rather than read whole"
  rm -f "$BOMB"
  $BIN folders --rescan >/dev/null 2>&1
  # ...and the bound must not have broken real collections, which is the whole
  # reason the claimed count cannot simply be ignored.
  check "$($BIN explain Cambria | grep -c 'Cambria.ttc')" "1" \
        "and a real .ttc collection still parses"
else
  echo "  SKIP  hostile-input test -- needs 'untofu folders --allow'"
fi

echo
echo "== cli contract =="
# A script has to be able to tell a typo from a success. usage() used to
# `exit(positional.isEmpty ? 1 : 0)`, which inverts both conventions at once:
# `--help` failed, and a misspelled subcommand SUCCEEDED while printing the
# manual to stdout with no error anywhere.
$BIN --help >/dev/null 2>&1
check "$?" "0" "--help succeeds"
$BIN help >/dev/null 2>&1
check "$?" "0" "so does the help subcommand"
$BIN definitely-not-a-command >/dev/null 2>&1
check "$?" "64" "an unknown subcommand fails with EX_USAGE"
$BIN >/dev/null 2>&1
check "$?" "64" "and so does no subcommand at all"

# ...and on the right stream, so the manual never lands in a pipeline that was
# expecting data.
CLIOUT=$(mktemp); CLIERR=$(mktemp)
$BIN --help >"$CLIOUT" 2>"$CLIERR"
check "$([ -s "$CLIOUT" ] && [ ! -s "$CLIERR" ] && echo 1 || echo 0)" "1" \
      "an asked-for manual goes to stdout"
$BIN definitely-not-a-command >"$CLIOUT" 2>"$CLIERR"
check "$([ ! -s "$CLIOUT" ] && [ -s "$CLIERR" ] && echo 1 || echo 0)" "1" \
      "an unasked-for one goes to stderr"
check "$(grep -c "unknown command 'definitely-not-a-command'" "$CLIERR")" "1" \
      "and names the command that was wrong"
rm -f "$CLIOUT" "$CLIERR"

# `untofu install --no-dialog` used to register an agent that shows dialogs: the
# plist ran `untofu run` with nothing after it, so every option was accepted in
# silence and dropped.
$BIN install --no-such-flag >/dev/null 2>&1
check "$?" "64" "install refuses an option it cannot pass to the agent"
check "$($BIN install --no-such-flag 2>&1 | grep -c 'Options it can carry')" "1" \
      "and says which ones it can"

echo
echo "== reporting the truth =="
# `untofu uninstall` printed "Removed ..." unconditionally, but it can only
# remove the login agent it installed itself. A Homebrew user — the install path
# the README recommends first — was told the agent was gone while it kept
# running and kept starting at every login.
# The suite stops the Homebrew service for its own isolation, so the
# "a Homebrew service remains" branch cannot fire here. What can be asserted
# in every configuration is the part that was actually wrong: it must not
# claim to have removed something it did not remove.
UNOUT=$($BIN uninstall 2>&1)
check "$(echo "$UNOUT" | grep -c 'no login agent of its own')" "1" \
      "uninstall says plainly when there was nothing of its own to remove"
check "$(echo "$UNOUT" | grep -c '^Removed the login agent')" "0" \
      "and does not claim a removal it did not perform"
$BIN uninstall >/dev/null 2>&1
check "$?" "0" "exiting 0 when nothing is left behind"

# The weekly update check wrote its answer to preferences.json and nothing ever
# said it aloud, so consenting to it changed nothing observable — and the .pkg
# audience, who have no `brew upgrade`, had no other route to a fix.
python3 -c "
import json,os
p=os.path.expanduser('$CACHE/preferences.json')
d=json.load(open(p)) if os.path.exists(p) else {}
d['lastSeenVersion']='99.9.9'
json.dump(d,open(p,'w'))"
check "$($BIN status | grep -c 'untofu 99.9.9 is available')" "1" \
      "a version the weekly check found is actually surfaced"
python3 -c "
import json,os
p=os.path.expanduser('$CACHE/preferences.json')
d=json.load(open(p)); d.pop('lastSeenVersion',None); json.dump(d,open(p,'w'))"
check "$($BIN status | grep -c 'is available')" "0" \
      "and nothing is claimed when there is no newer version"

echo
echo "== stats =="
# An agent with no icon and no window gives a user no way to know it works. The
# counters are the answer, and they have to be counted rather than grepped back
# out of log prose — the first attempt at seeding read "local index: 581
# unregistered face(s)", a startup report, as 581 documents helped.
STATSLOG="$CACHE/.statstest.log"
cat > "$STATSLOG" <<'LOGEOF'
2026-08-15 09:57:15 untofu running — 2 face(s) cached
2026-08-15 09:57:15 local index: 581 unregistered face(s) from 675 walked file(s)
2026-08-15 10:01:02 local Calibri  (pid 100) <- Microsoft Office
2026-08-15 10:01:03 local Aptos  (pid 100) <- Microsoft Office
2026-08-15 10:02:00 hit  Lora-Regular  (pid 101)
2026-08-15 10:03:00 fetched Karla <- ofl/karla/Karla.ttf (12 face(s) indexed)
2026-08-15 10:04:00 unresolved ZZNope — no Google Fonts family answers to it
2026-08-15 10:04:04 unresolved panel: ZZNope, ZZOther
2026-08-15 10:05:00 adopted the record: 581 local face(s), 13 from folders
2026-08-15 10:06:00 reloaded — 0 cached face(s), 581 local face(s)
LOGEOF
rm -f "$CACHE/stats.json"
UNTOFU_LOG="$STATSLOG" $BIN stats >/dev/null 2>&1
statfield() { python3 -c "
import json,os
try: print(json.load(open(os.path.expanduser('$CACHE/stats.json')))['$1'])
except Exception: print('missing')"; }
check "$(statfield servedLocal)" "2" "counts real local serves"
check "$(statfield servedCache)" "1" "counts cache hits"
check "$(statfield fetched)"     "1" "counts fetches"
check "$(statfield unresolved)"  "1" "counts genuine misses, not the panel line"
# The three lines that are prose about the index, not work done for anyone.
check "$(UNTOFU_LOG="$STATSLOG" $BIN stats | grep -cE '^ +58[01] ')" "0" \
      "a startup index report is not mistaken for hundreds of serves"
rm -f "$STATSLOG" "$CACHE/stats.json"

echo
echo "== name forms =="
# All four of these are fonts untofu could serve and did not, which is the worst
# kind of bug this tool has: it is wrong about a font it already holds.

# Localized name records used to overwrite the English ones, because the record
# loop kept "last platform-3 wins" and never looked at languageID. Records are
# sorted with English first, so the localized name always won and the English one
# was discarded before anything downstream saw it. Measured across the Office
# bundles and /System/Library/Fonts: 319 of 1574 faces lost their English nameID 1.
if [ -d "/Applications/Microsoft Excel.app/Contents/Resources/DFonts" ]; then
  localname() { $BIN explain "$1" | sed -n 's/^local: *//p'; }
  for n in SimHei KaiTi FangSong SimSun DengXian; do
    check "$(localname "$n" | grep -c 'Microsoft Office')" "1" "the English name '$n' resolves"
  done
  # ...and the localized spelling must keep working: scoring decides what to CALL
  # a face, not what it can be FOUND by.
  check "$(localname '黑体' | grep -c 'Microsoft Office')" "1" "and the localized spelling still resolves"
else
  echo "  SKIP  CJK name tests (Microsoft Excel is not installed)"
fi

# A URL path arriving where a family belongs. Reported from the wild as
# "/fonts/inter/Inter Medium" — a page naming its self-hosted webfont — which
# untofu slugged to "fontsinterintermedium" and then declared missing.
check "$($BIN explain '/fonts/inter/Inter Medium' | grep -c 'normalised.*-> *Inter Medium')" "1" \
      "a path arriving as a font name is reduced to the name"
check "$($BIN explain 'Inter([bad])' | grep -c 'refused')" "1" \
      "and a name with reserved characters is refused outright"

# A variable-font instance name, reported twice from Gemini. Google Sans Flex is
# in google/fonts; the axis suffix was why it was declared missing.
check "$($BIN explain 'GoogleSansFlex-Regular_opsz220000_wdth_wght12C0000_GRAD_ROND640000_slnt' \
          | grep -c 'normalised.*-> *GoogleSansFlex-Regular$')" "1" \
      "a variation-instance name is reduced to the font it is an instance of"
check "$($BIN explain 'Foo_Bold' | grep -c normalised)" "0" \
      "but an underscore that is not followed by axis tags is left alone"
# A name a PDF invented for a font it never named, reported from Preview.
check "$($BIN explain 'font00000000305204aa' | grep -c 'refused')" "1" \
      "a PDF's synthetic font00000000… name is refused without a lookup"
check "$($BIN explain 'ABCDEF+Lobster-Regular' | grep -c 'normalised.*-> *Lobster-Regular$')" "1" \
      "and a PDF subset tag is dropped from the front of a real name"

# Spaced display form. A font menu shows "Inter Medium", so that is what
# applications ask for, and google/fonts has ofl/inter — not ofl/intermedium.
check "$($BIN explain 'Inter Medium' | grep -c 'intermedium, inter')" "1" \
      "a spaced Family Style name also tries the family alone"
# ...without letting a real two-word family degrade to its first word.
check "$($BIN explain 'Playfair Display' | grep -c 'playfairdisplay, playfair')" "1" \
      "a genuinely two-word family tries its full spelling first"

echo
echo "== local fonts =="
# Most "missing" fonts are on the disk already and merely registered to nobody.
# The portable half of this uses a font planted in a gated folder of the suite's
# own, so it runs the same on a machine with no Office and no Adobe installed.
LOCALSRC="$CACHE/fonts/local-selftest.ttf"
rm -rf "$CACHE"; mkdir -p "$CACHE/fonts"
curl -sL -o "$LOCALSRC" \
  "https://raw.githubusercontent.com/google/fonts/main/ofl/lora/Lora%5Bwght%5D.ttf"
PLANTED="$TESTSTASH/folder/untofu-selftest-Lora.ttf"
# The sections above wipe the cache directory, and the user's preferences live
# in it — so without putting them back first, every test below would see a
# freshly-defaulted "not opted in" and skip itself no matter how the machine is
# actually configured.
restore_prefs
# The real gated folders are behind TCC, and the tests must never be the thing
# that makes macOS interrupt someone — or, on 27.2, silently record a refusal.
# These walk the suite's own two directories instead (UNTOFU_TEST_STASHES), so
# they can be switched on unasked; the user's own setting is restored at exit.
$BIN folders --allow >/dev/null 2>&1
PERSONAL=$($BIN folders | grep -c '^Also searched')
if [ "$PERSONAL" != "1" ]; then
  echo "  SKIP  gated-stash tests -- could not enable the test folders"
elif [ -s "$LOCALSRC" ]; then
  cp "$LOCALSRC" "$PLANTED"

  # A plain run must NOT pick it up: the CLI does not walk gated stashes either
  # unless asked. Only --rescan does, and only because the user typed it.
  $BIN local >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *Test folder')" "0" \
        "a new font in a gated folder is not picked up without --rescan"

  $BIN folders --rescan >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *Test folder')" "1" \
        "--rescan reads the gated folders and finds it"

  # ...and from then on it is served without those folders being opened again.
  # A vendor prefix is not a family. A real miss report came back claiming
  # "MS Outlook" was found locally because "MS Reference Sans Serif" is on the
  # disk — they share nothing but the two letters, so the dialog offered a
  # meaningless consolation and the report carried found_locally: true about a
  # font that is nowhere on the machine.
  check "$($BIN explain 'MS Outlook' | grep -c '^local: *not found')" "1" \
        "a shared vendor prefix does not count as a relative"

  check "$($BIN local | grep -c 'never opened by this process')" "1" \
        "later runs serve it from the record, without opening anything gated"
  check "$($BIN local | grep -c 'served from the recorded index')" "1" \
        "and say how many files they took on trust"
  check "$(python3 -c "
import json,os
d=json.load(open(os.path.expanduser('$CACHE/local-index.json')))
print(1 if any(e['gated'] for e in d['files'].values()) else 0)" 2>/dev/null)" "1" \
        "the record marks which entries came from gated stashes"

  # --rebuild means "re-read everything", and a plain run cannot re-read a gated
  # folder. It used to forget them instead: the carry-forward read from a record
  # that --rebuild had just emptied, so one `untofu local --rebuild` deleted
  # every font recorded from Downloads, Adobe and Office's cache.
  $BIN local --rebuild >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *Test folder')" "1" \
        "--rebuild keeps what was recorded from the gated folders"

  rm -f "$PLANTED"
  $BIN folders --rescan >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *not found')" "1" \
        "and a rescan forgets it once the file is gone"

  # --- a font inside ANOTHER application's container -------------------------
  # macOS 27.2 will not let the agent hand one of these out. The agent logged
  # `local Segoe UI <- Office cloud fonts`, counted a serve, and the application
  # got Helvetica: the system refused to issue the sandbox extension, silently,
  # because neither side may read Office's group container. So those are copied
  # out by the foreground walk and served from the copy.
  CONTAINED="$TESTSTASH/container/4/CloudFonts/Lora/41119599467.ttf"
  STAGED="$CACHE/staged/test-container/4/CloudFonts/Lora/41119599467.ttf"
  mkdir -p "$(dirname "$CONTAINED")"
  cp "$LOCALSRC" "$CONTAINED"
  servedfrom(){ $BIN explain "$1" | sed -n 's/^local: *//p' | sed 's/.* — //'; }
  received(){ "$SCRATCH_PROBE" "$1" 2>/dev/null; }

  $BIN folders --rescan >/dev/null 2>&1
  check "$(servedfrom Lora-Regular)" "$STAGED" \
        "a font in another app's container is recorded at a private copy, not in place"
  check "$(cmp -s "$CONTAINED" "$STAGED" && echo same)" "same" \
        "and the copy is the font, byte for byte"

  # Outcomes, not announcements: what a real CoreText client is handed. The
  # control comes first — with no agent running the font must NOT arrive, or
  # everything after this is measuring a font that was installed all along.
  check "$(received Lora-Regular | cut -f1 | grep -c '^Lora')" "0" \
        "control: with no agent running, the font does not reach an application"
  # An unreachable API, so a miss cannot be papered over by fetching Lora from
  # Google Fonts — the only way to get it here is from the copy.
  UNTOFU_GITHUB_API=http://127.0.0.1:9 $BIN run --quiet > "$CACHE/.stage.log" 2>&1 &
  STAGEPID=$!
  sleep 4
  check "$(received Lora-Regular | cut -f2)" "$STAGED" \
        "the agent hands an application the private copy"

  # A record written before any of this existed names the file where it lies.
  # That is the path macOS refuses, so it must not be offered at all: a serve
  # that renders as a substitute is worse than an honest miss.
  # Keyed the way a real walk keyed it: by the RESOLVED path. The suite's own
  # spelling of a temp directory is /var/…, a walk records /private/var/…, and a
  # test that planted the first form passed while a record in the second was
  # still being served from inside the container.
  python3 -c "
import json,os
p='$CACHE/local-index.json'
d=json.load(open(p))
d['files'][os.path.realpath('$CONTAINED')]=d['files'].pop('$STAGED')
json.dump(d, open(p,'w'))"
  sleep 5      # the agent polls the record every 2s
  check "$(received Lora-Regular | cut -f1 | grep -c '^Lora')" "0" \
        "a record still pointing inside the container is not offered"
  check "$($BIN status | grep -c 'NOT being served')" "1" \
        "and status says a rescan is owed"
  $BIN folders --rescan >/dev/null 2>&1
  sleep 3
  check "$(received Lora-Regular | cut -f2)" "$STAGED" \
        "which a rescan puts right"
  kill $STAGEPID 2>/dev/null; wait $STAGEPID 2>/dev/null
  rm -f "$CACHE/.stage.log"

  # Refused is not empty. A rescan run from an application macOS will not let
  # in used to see no files and conclude there were none — forgetting every
  # font recorded there. With copies involved it would also delete them.
  chmod 000 "$TESTSTASH"
  REFUSED=$($BIN folders --rescan 2>&1)
  chmod 755 "$TESTSTASH"
  check "$(echo "$REFUSED" | grep -c 'refused access to Test container')" "1" \
        "a folder that cannot be opened is reported as refused"
  check "$(servedfrom Lora-Regular)" "$STAGED" \
        "and what was recorded from it is kept, not forgotten"
  check "$([ -f "$STAGED" ] && echo kept || echo deleted)" "kept" \
        "along with the copy it is served from"

  rm -f "$CONTAINED"
  $BIN folders --rescan >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *not found')" "1" \
        "a font removed from the container is forgotten on the next rescan"
  check "$([ -e "$STAGED" ] && echo left || echo gone)" "gone" \
        "and its copy is deleted with it"

  # --- walks that overlap ----------------------------------------------------
  # A walk reads the record, works, and writes the record back whole. Two that
  # overlap each write their own view and the later one wins. A real walk takes
  # a tenth of a second warm and half a minute cold, neither of which is a test,
  # so UNTOFU_TEST_WALK_DELAY holds one open between the read and the write.
  wait_for_walks() {   # $1 = how many finished walks, $2 = seconds to allow
    local waited=0
    while [ "$waited" -lt "$(( ${2:-20} * 5 ))" ]; do
      [ "$(grep -c 'debug: local index:' "$CACHE/.walk.log" 2>/dev/null)" -ge "$1" ] && return 0
      sleep 0.2; waited=$((waited+1))
    done
    return 1
  }
  start_slow_agent() { # $1 = seconds each walk is held open
    UNTOFU_TEST_WALK_DELAY="$1" $BIN run --quiet -v > "$CACHE/.walk.log" 2>&1 &
    WALKPID=$!
    local waited=0
    while [ "$waited" -lt 50 ] && ! grep -q 'untofu running' "$CACHE/.walk.log" 2>/dev/null; do
      sleep 0.2; waited=$((waited+1))
    done
    sleep 0.5          # inside its first walk now, and holding it
  }

  # Two in one process: the startup walk, and the one a SIGHUP asks for. Without
  # the walk lock both begin from the same empty record and both read every
  # file; with it the second waits and finds the work already done.
  rm -f "$CACHE/local-index.json"
  start_slow_agent 2
  kill -HUP $WALKPID
  wait_for_walks 2 20
  kill $WALKPID 2>/dev/null; wait $WALKPID 2>/dev/null
  WALKREADS=$(grep 'debug: local index:' "$CACHE/.walk.log" | sed -E 's/.*\(([0-9]+) read\).*/\1/' | tr '\n' ' ')
  # The first number is the control: zero would mean the record was already
  # warm, and then the second being zero proves nothing at all.
  check "$([ "$(echo $WALKREADS | cut -d' ' -f1)" -gt 0 ] 2>/dev/null && echo 1 || echo 0)" "1" \
        "control: the first of two overlapping walks really reads the files (read: $WALKREADS)"
  check "$(echo $WALKREADS | cut -d' ' -f2)" "0" \
        "the second waits for the first and re-reads nothing"

  # Two in different processes: the agent is mid-walk, holding a record that
  # knows nothing of a font, when a foreground rescan records it. The agent used
  # to finish and write its older view over the top — the rescan reported
  # success and the font was gone a moment later.
  rm -f "$PLANTED"
  $BIN folders --rescan >/dev/null 2>&1
  start_slow_agent 3
  cp "$LOCALSRC" "$PLANTED"
  $BIN folders --rescan >/dev/null 2>&1
  check "$($BIN explain Lora-Regular | grep -c '^local: *Test folder')" "1" \
        "control: the rescan recorded the font while the agent was mid-walk"
  wait_for_walks 2 20         # the walk it was in, and the one the rescan asked for
  kill $WALKPID 2>/dev/null; wait $WALKPID 2>/dev/null
  check "$(python3 -c "
import json,os
d=json.load(open(os.path.expanduser('$CACHE/local-index.json')))['files']
print(sum(1 for k in d if os.path.realpath(k) == os.path.realpath('$PLANTED')))" 2>/dev/null)" "1" \
        "and the agent finishing its own walk does not write over it"
  rm -f "$PLANTED" "$CACHE/.walk.log"

  cp "$LOCALSRC" "$CONTAINED"
  $BIN folders --rescan >/dev/null 2>&1
  $BIN folders --deny >/dev/null 2>&1
  check "$([ -e "$CACHE/staged" ] && echo left || echo gone)" "gone" \
        "folders --deny deletes every copy it made"
  rm -f "$CONTAINED"
  restore_prefs
else
  echo "  SKIP  gated-stash tests (could not download a font to plant)"
fi

# The default must reach nothing that prompts. This is the assertion that keeps
# a future stash from quietly reintroducing the interruption.
check "$($BIN folders | sed -n '/^Searched with no permission needed:/,/^$/p' \
          | grep -cE '/Users/|Group Containers|Downloads')" "0" \
      "nothing searched by default is behind a permission prompt"
check "$($BIN local --rebuild 2>/dev/null | sed -n '/^Read directly:/,/^$/p' \
          | grep -cE 'Downloads|Group Containers|CoreSync')" "0" \
      "and a default scan opens none of those directories"
check "$($BIN local --rebuild 2>/dev/null | grep -c '^Read directly:')" "1" \
      "and says which directories it did open"

# The pid file lives in the cache directory, so anything that clears the cache
# orphans it — and every CLI change needing the agent to notice then silently
# does nothing while reporting success. A `folders --rescan` recorded 581 faces
# once while the running agent went on serving 544.
$BIN run --quiet > "$CACHE/.sigtest.log" 2>&1 &
SIGPID=$!
sleep 3
rm -f "$CACHE/untofu.pid"                       # as clearing the cache would
$BIN fetch Cardo-Regular >/dev/null 2>&1
sleep 2
check "$(grep -c 'reloaded' "$CACHE/.sigtest.log")" "1" \
      "a running agent is still reachable once its pid file is gone"
kill $SIGPID 2>/dev/null; wait $SIGPID 2>/dev/null
rm -f "$CACHE/.sigtest.log"

# The index is cached against size and modification date. Reading every file
# every time was the original shape, chosen on a warm benchmark of 0.13s — the
# wrong measurement, because these stashes are 1.35 GB and the first run after a
# boot took 34 seconds, racing the user's first document.
rm -f "$CACHE/local-index.json"
first=$($BIN local 2>/dev/null | grep -c 'Read [0-9]* file')
check "$first" "1" "a fresh install reads the font files"
check "$($BIN local 2>/dev/null | grep -c 'nothing was read from disk')" "1" \
      "and the next run reads none of them"
check "$($BIN local --rebuild 2>/dev/null | grep -c 'Read [0-9]* file')" "1" \
      "--rebuild re-reads them anyway"

# Fast is worthless if it is also wrong: the cached index has to resolve exactly
# as a freshly-parsed one does.
$BIN local --rebuild 2>/dev/null | sed '/face(s) from/,$d' > "$CACHE/.idx-rebuild"
$BIN local           2>/dev/null | sed '/face(s) from/,$d' > "$CACHE/.idx-reused"
if diff -q "$CACHE/.idx-rebuild" "$CACHE/.idx-reused" >/dev/null 2>&1; then
  ok "the cached index resolves identically to a full re-read"
else
  bad "the cached index differs from a full re-read"
fi
rm -f "$CACHE/.idx-rebuild" "$CACHE/.idx-reused"

# Office ships 251 faces inside its bundles. Every one of them carries the
# family name, so a request for bare "Calibri" is satisfiable by Calibrii.ttf and
# the document silently comes out in italic — which is what the face scoring in
# LocalFonts.refresh exists to prevent.
if [ -d "/Applications/Microsoft Excel.app/Contents/Resources/DFonts" ]; then
  localfile(){ $BIN explain "$1" | sed -n 's/^local: *//p' | sed 's/.* — //'; }
  check "$(basename "$(localfile Calibri)")"        "Calibri.ttf"  "bare Calibri resolves to the regular face"
  check "$(basename "$(localfile Calibri-Italic)")" "Calibrii.ttf" "an exact face name still resolves to that face"
  check "$($BIN local | grep -c '^Microsoft Office')" "1" "reports Office as the origin of what it found"
else
  echo "  SKIP  Office bundle tests (Microsoft Excel is not installed)"
fi

echo
echo "== catalogue warming =="
# The word rule that suppresses Microsoft's symbol fonts stands down without a
# family catalogue to veto against, and for three releases nothing fetched one:
# knownFamilySlugs() was called only by `untofu scan`. A user who never scanned a
# document never had a catalogue, so the suppression shipped in 0.4.5 did nothing
# for them — every Office document went on producing the dialog. It worked here
# only because testing had scanned something and left the file behind.
rm -f "$CACHE/families.json"
check "$($BIN explain 'HoloLens MDL2 Assets' | grep -c '^proprietary: no')" "1" \
      "with no catalogue the word rule stands down (this is the failure mode)"
$BIN run --quiet > "$CACHE/.warm.log" 2>&1 &
WARMPID=$!
for _ in $(seq 1 40); do [ -s "$CACHE/families.json" ] && break; sleep 1; done
kill $WARMPID 2>/dev/null; wait $WARMPID 2>/dev/null
check "$([ -s "$CACHE/families.json" ] && echo 1 || echo 0)" "1" \
      "the agent fetches a catalogue at startup without being asked to scan"
check "$($BIN explain 'HoloLens MDL2 Assets' | grep -c '^proprietary: yes')" "1" \
      "and the symbol-font suppression then engages"

echo
echo "== state watch =="
# The agent used to learn about a changed record only by being signalled, and
# twice that failed silently: the pid file was cleared along with the cache, and
# the test suite restored files with no way to say so. Both times `untofu status`
# reported the truth while the running agent served a stale index.
restore_prefs
if [ "$($BIN folders | grep -c '^Also searched')" = "1" ]; then
  # Make sure the record is in THIS build's format first. A snapshot left by an
  # older or newer untofu is legitimately unusable, so the agent rebuilds instead
  # of adopting it, and the test would be measuring that instead of the watch.
  $BIN local --rebuild >/dev/null 2>&1
  cp "$CACHE/local-index.json" "$CACHE/.watch-good.json"
  $BIN run --quiet -v > "$CACHE/.watch.log" 2>&1 &
  WATCHPID=$!
  sleep 5

  # Degrade the record IN PLACE and say nothing. In place matters: a vnode watch
  # on the directory would miss this, which is why the watch polls instead.
  # Drop half the entries, not just the gated ones. Removing "the gated entries"
  # is a no-op whenever there are none, and then both writes are byte-identical:
  # same size, same second, so the size+mtime fingerprint cannot see the second
  # one and the test fails while proving nothing about the watch. Halving always
  # changes the file.
  python3 -c "
import json
p='$CACHE/local-index.json'
d=json.load(open(p))
keys=sorted(d['files'])[:max(1, len(d['files'])//2)]
d['files']={k:d['files'][k] for k in keys}
json.dump(d, open(p,'w'))"
  # ...and prove the mutation was real, so a no-op can never masquerade as a pass.
  check "$([ "$(wc -c < "$CACHE/local-index.json")" -ne "$(wc -c < "$CACHE/.watch-good.json")" ] && echo 1 || echo 0)" "1" \
        "the record really did change size before the watch is judged"
  # Wait for the count to reach N rather than sleeping a fixed time and
  # asserting. The poll runs every 2s with leeway, and a fixed sleep made this
  # flaky enough to abort a release: the suite passed standalone and failed
  # inside release.sh, on the same machine, minutes apart.
  wait_for_acts() {   # $1 = count to reach, $2 = seconds to allow
    local waited=0
    while [ "$waited" -lt "${2:-30}" ]; do
      [ "$(grep -c 'state changed on disk' "$CACHE/.watch.log")" -ge "$1" ] && return 0
      sleep 1; waited=$((waited+1))
    done
    return 1
  }

  if wait_for_acts 1 30; then
    ok "the agent notices a record changed in place, with no signal"
  else
    bad "the agent never noticed a record changed in place"
  fi

  cp "$CACHE/.watch-good.json" "$CACHE/local-index.json"
  if wait_for_acts 2 30; then
    ok "and notices it being restored"
  else
    bad "the agent never noticed the record being restored"
  fi

  # Its own writes must not wake it, or it churns forever. This one is a
  # negative, so it does have to wait out a fixed window — several poll
  # intervals, to be sure nothing was merely slow.
  BEFORE_ACTS=$(grep -c 'state changed on disk' "$CACHE/.watch.log")
  $BIN fetch Cardo-Regular >/dev/null 2>&1
  sleep 8
  check "$(grep -c 'state changed on disk' "$CACHE/.watch.log")" "$BEFORE_ACTS" \
        "and its own writes do not wake it"

  kill $WATCHPID 2>/dev/null; wait $WATCHPID 2>/dev/null
  rm -f "$CACHE/.watch.log" "$CACHE/.watch-good.json"
else
  echo "  SKIP  state-watch tests -- needs the gated stashes enabled to be meaningful"
fi

echo
echo "== preferences =="
# A settings file that cannot be decoded used to fall back to defaults in
# silence, so the file said searchPersonalFolders:true while every process read
# false. The encoder writes ISO8601 dates; a decoder without a matching strategy
# throws on the first one, which meant a single update check silently discarded
# every choice the user had made.
PREFS="$CACHE/preferences.json"
mkdir -p "$CACHE"
cat > "$PREFS" <<'JSON'
{
  "lastUpdateCheck" : "2026-08-29T17:07:38Z",
  "searchPersonalFolders" : true,
  "suppressedNames" : [ "someprivatefont-bold" ],
  "updateChecksAllowed" : true,
  "updateOfferMade" : true
}
JSON
check "$($BIN status | grep -c '^folders: *including')" "1" \
      "a settings file containing a date still decodes"
check "$($BIN status | grep -c '^updates: *allowed')" "1" \
      "and every other setting in it survives"
check "$($BIN suppressed | grep -c 'someprivatefont-bold')" "1" \
      "including the suppressed-name list"

# Round-tripping must not lose anything either: writing one setting rewrites the
# whole file, so a field that failed to decode would be silently dropped.
$BIN unsuppress someprivatefont-bold >/dev/null 2>&1
check "$($BIN status | grep -c '^folders: *including')" "1" \
      "and changing one setting does not reset the others"
rm -f "$PREFS"

echo
echo "== failure kinds =="
# A rate limit, a dropped connection and a genuine 404 used to be the same
# thing: GoogleFonts.listing returned nil for all three, so Fetcher fell through
# to markUnresolved — a six-hour suppression plus the "commercial or private
# font" dialog — for a font that is on Google Fonts and merely could not be
# looked up. UNTOFU_GITHUB_API points the client at a local server so all three
# can be exercised without waiting out a real rate limit.
FAKE_PY="$CACHE/untofu-selftest-fake.py"
mkdir -p "$CACHE"
cat > "$FAKE_PY" <<'FAKEEOF'
import sys, http.server
CODE = int(sys.argv[1]); PORT = int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(CODE); self.send_header('Content-Type','application/json')
        self.end_headers(); self.wfile.write(b'{"message":"simulated"}')
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', PORT), H).serve_forever()
FAKEEOF
python3 "$FAKE_PY" 403 8761 >/dev/null 2>&1 & FAKE403=$!
python3 "$FAKE_PY" 404 8762 >/dev/null 2>&1 & FAKE404=$!
sleep 1

kind_probe() {   # $1 = api base -> "<exit>:<poisoned?>"
  printf '{}' > "$CACHE/negative.json"
  UNTOFU_GITHUB_API="$1" $BIN fetch Karla-Regular >/dev/null 2>&1
  local rc=$?
  local poisoned
  poisoned=$(python3 -c "
import json
try:
    d=json.load(open('$CACHE/negative.json'))
    print('poisoned' if any('karla' in k for k in d) else 'clean')
except Exception: print('clean')")
  echo "$rc:$poisoned"
}
rm -f "$CACHE/fonts/Karla"* 2>/dev/null
python3 -c "
import json
try:
    d=json.load(open('$CACHE/index.json'))
    json.dump({k:v for k,v in d.items() if 'karla' not in k}, open('$CACHE/index.json','w'))
except Exception: pass"

check "$(kind_probe http://127.0.0.1:8761)" "2:clean" \
      "a rate limit does not become 'this font does not exist'"
check "$(kind_probe http://127.0.0.1:9998)" "2:clean" \
      "nor does an unreachable network"
check "$(kind_probe http://127.0.0.1:8762)" "1:poisoned" \
      "but a real 404 still counts as a miss and is cached"

# The listing can be perfectly fine and the DOWNLOAD still fail. download() used
# to arm a pause only for 403/429 and status 0, and Fetcher recovered the reason
# by asking whether a pause was armed — so a 5xx from raw.githubusercontent.com,
# or a 200 with an empty body behind a captive portal, produced a bare nil,
# no pause, and a confident "this font does not exist".
cat > "$CACHE/untofu-selftest-fake2.py" <<'FAKE2EOF'
import sys, json, http.server
PORT = int(sys.argv[1]); DL = int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/file'):
            self.send_response(DL); self.end_headers(); self.wfile.write(b''); return
        body = json.dumps([{ "type":"file", "name":"Karla[wght].ttf",
                             "download_url": f"http://127.0.0.1:{PORT}/file/Karla.ttf" }]).encode()
        self.send_response(200); self.send_header('Content-Type','application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', PORT), H).serve_forever()
FAKE2EOF
python3 "$CACHE/untofu-selftest-fake2.py" 8763 500 >/dev/null 2>&1 & FAKEDL=$!
sleep 1
check "$(kind_probe http://127.0.0.1:8763)" "2:clean" \
      "a good listing whose download 5xxs is not a miss either"
kill $FAKEDL 2>/dev/null; wait $FAKEDL 2>/dev/null
rm -f "$CACHE/untofu-selftest-fake2.py"

# And the strongest evidence gets the harshest treatment if install failure is
# mistaken for absence: by this point the file has downloaded, parsed, and
# answered to the exact name asked for.
printf '{}' > "$CACHE/negative.json"
rm -f "$CACHE"/fonts/Karla*.ttf 2>/dev/null
python3 -c "
import json
try:
    d=json.load(open('$CACHE/index.json'))
    json.dump({k:v for k,v in d.items() if 'karla' not in k}, open('$CACHE/index.json','w'))
except Exception: pass"
chmod 500 "$CACHE/fonts"
$BIN fetch Karla-Regular >/dev/null 2>&1
INSTALL_RC=$?
chmod 755 "$CACHE/fonts"
INSTALL_NEG=$(python3 -c "
import json
d=json.load(open('$CACHE/negative.json'))
print('poisoned' if any('karla' in k for k in d) else 'clean')")
check "$INSTALL_RC:$INSTALL_NEG" "2:clean" \
      "a font that downloads and verifies but cannot be installed is not a miss"

kill $FAKE403 $FAKE404 2>/dev/null; wait $FAKE403 $FAKE404 2>/dev/null
rm -f "$FAKE_PY"

echo
echo "== concurrency =="
rm -rf "$CACHE"
# Each fetch stages downloads in its own scratch directory. A shared one is a
# race: the first to finish deletes the staging area out from under the others.
for f in Karla-Regular Rubik-Regular Lora-Regular; do $BIN fetch "$f" >/dev/null 2>&1 & done
wait
check "$($BIN list | grep -cE '^  (karla|rubik|lora)-regular  ->')" "3" "three concurrent fetches all land"
check "$(ls -a "$CACHE/fonts" | grep -c incoming)" "0" "no scratch directories left behind"

# Those are three separate PROCESSES, so they are concurrent whatever the agent's
# own resolve queue does. Nothing above this line exercises Provider.queue at all
# — you could set maxConcurrentOperationCount to 1, or leave it the serial
# DispatchQueue it used to be, and every other test in this file still passes.
#
# So: drive real misses through a running agent, and use SIX DISTINCT families,
# which is the part that makes the assertion capable of failing. The obvious
# version — Raleway-Bold plus RalewayRoman-Regular — cannot fail, because both
# names come out of the same parse of the same Raleway[wght].ttf and either fetch
# alone satisfies both halves.
#
# What this catches: with the old Cache.persist (`index = mergedIndex`), a worker
# finishing while another sat inside persist had its entry dropped from memory
# and then from disk. Measured before the fix: 1 lost in 2 of 3 runs, always with
# every file present in fontsDir — the font on disk, indexed under nothing, after
# the user was told to reopen their document. After: 5 of 5 clean.
rm -rf "$CACHE"; mkdir -p "$CACHE/fonts"
CONC_FONTS="Karla-Regular Rubik-Regular Lora-Regular Cardo-Regular Arvo Inconsolata-Regular"
$BIN run --quiet > "$CACHE/.conc.log" 2>&1 &
CONC_AGENT=$!
sleep 3
CONC_PROBES=""
for f in $CONC_FONTS; do
  "$SCRATCH_PROBE" "$f" >/dev/null 2>&1 &
  CONC_PROBES="$CONC_PROBES $!"
done
# Only the probes: a bare `wait` also waits on the agent, which never exits.
for pp in $CONC_PROBES; do wait "$pp" 2>/dev/null; done

conc_present() {
  local c=0 f key
  for f in $CONC_FONTS; do
    key=$(echo "$f" | tr 'A-Z' 'a-z')
    $BIN list 2>/dev/null | grep -q "^  $key  ->" && c=$((c+1))
  done
  echo "$c"
}
# Poll on the six names asked for. Counting total index entries is useless — one
# variable font indexes dozens of siblings, so the count clears six immediately.
for _ in $(seq 1 90); do [ "$(conc_present)" -ge 6 ] && break; sleep 1; done

check "$(conc_present)" "6" "a burst of six distinct misses all reach the index"
CONC_ORPHAN=0
CONC_DETAIL=""
for f in $CONC_FONTS; do
  key=$(echo "$f" | tr 'A-Z' 'a-z')
  file=$($BIN list 2>/dev/null | awk -v k="^  $key  ->" '$0 ~ k {print $3}')
  if [ -n "$file" ] && [ ! -f "$CACHE/fonts/$file" ]; then
    CONC_ORPHAN=$((CONC_ORPHAN+1))
    CONC_DETAIL="$CONC_DETAIL
        $key -> $file (absent)"
  fi
done
check "$CONC_ORPHAN" "0" "and every one of them points at a file that exists"
if [ "$CONC_ORPHAN" != "0" ]; then
  echo "        --- orphans ---$CONC_DETAIL"
  echo "        --- fontsDir actually contains ---"
  ls -1 "$CACHE/fonts" 2>/dev/null | sed 's/^/          /'
fi
kill $CONC_AGENT 2>/dev/null; wait $CONC_AGENT 2>/dev/null

echo
echo "== browser policy =="
check "$($BIN policy $$ | grep -c 'may fetch')" "1" "an ordinary process may fetch"

# Electron apps render web pages in "<App> Helper (Renderer)", which asks for
# whatever a page's CSS names, as a browser does: 8 of the 13 dialogs logged
# between September and November came from Claude's and Slack's. A stand-in at
# the same kind of path, since a copied /bin/sleep is killed on launch.
HELPWORK=$(mktemp -d)
printf 'import Foundation\nThread.sleep(forTimeInterval: 15)\n' > "$HELPWORK/nap.swift"
if swiftc -O "$HELPWORK/nap.swift" -o "$HELPWORK/nap" 2>/dev/null; then
  for kind in Renderer GPU; do
    d="$HELPWORK/Fake.app/Contents/Frameworks/Fake Helper ($kind).app/Contents/MacOS"
    mkdir -p "$d"; cp "$HELPWORK/nap" "$d/Fake Helper ($kind)"
    "$d/Fake Helper ($kind)" & HP=$!
    sleep 0.5
    eval "HELPER_$kind=\"\$($BIN policy $HP | tail -1)\""
    kill $HP 2>/dev/null; wait $HP 2>/dev/null
  done
  check "$(echo "$HELPER_Renderer" | grep -c 'treated as a browser')" "1" \
        "an Electron renderer helper is treated as a browser"
  check "$(echo "$HELPER_GPU" | grep -c 'may fetch')" "1" \
        "but the app's other helpers are not"
else
  bad "could not build the stand-in helper process"
fi
rm -rf "$HELPWORK"

CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
if [ -x "$CHROME" ]; then
  # A throwaway profile, so this never touches the user's real Chrome or its
  # tabs. A long-lived renderer caches its font lookups, so reusing the running
  # instance silently tests nothing — the first attempt at this passed for that
  # reason rather than because the policy worked.
  BWORK=$(mktemp -d)
  rm -rf "$CACHE" /tmp/ff-selftest-chrome
  cat > "$BWORK/local.html" <<'HTML'
<!doctype html><meta charset="utf-8">
<style>@font-face{font-family:"T";src:local("Manrope")}body{font-family:"T",serif}</style>
<p>local() lookup</p>
HTML
  $BIN run -q -v > "$BWORK/d.log" 2>&1 &
  BD=$!
  sleep 2
  # Headless, and the OLD --headless deliberately. This used to launch a visible
  # Chrome window and sleep 18 seconds, every run of the suite. Measured on
  # Chrome 152, when a sandboxed renderer's lookup still arrived (see below):
  #   --headless      --dump-dom             hook fires, 1.5s, exits by itself
  #   --headless=new  --screenshot           hook does NOT fire — silently useless
  #   --headless=new  --virtual-time-budget  hook fires but never exits
  # --dump-dom forces load and layout and then quits, so no sleep is needed at
  # all. If Chrome ever drops the old --headless this test FAILS rather than
  # passing quietly, because it asserts the hook actually fired.
  #
  # Backgrounded and polled rather than waited on. Chrome exits by itself in
  # 1.5s in isolation but took the full ceiling inside the suite, so waiting for
  # it to quit made the test SLOWER than the visible-window version it replaced.
  # What we actually care about is whether the hook fired, so watch for that and
  # stop the moment it is observed — typically a second or two. If it never
  # fires, we spend the ceiling and then fail, which is the right outcome.
  #
  # --no-sandbox is what makes this exercise anything at all. On macOS 27.2.1 a
  # renderer inside Chrome's sandbox never reaches the font-request hook: its
  # lookup is dropped before the agent is asked, so in Chrome's default
  # configuration the page is simply never heard from. Measured on 2026-11-20,
  # all headless:
  #   Chrome 158, sandboxed                     no request for Manrope, ever
  #   Chrome for Testing 151, sandboxed         the same
  #   chrome-headless-shell 151, sandboxed      the same
  #   each of those three with --no-sandbox     `miss Manrope`, from the renderer
  # 151 is older than the 152 this was calibrated on, and it is cut off just the
  # same today, so a newer Chrome is not what changed. That leaves the system as
  # the suspect — but by elimination only: nothing here was run on an older
  # macOS. Nothing else moved it for a sandboxed Chrome 158: the page held open
  # for 20 seconds, --headless=new, --headless=old, --screenshot,
  # --print-to-pdf, --virtual-time-budget, larger text, local() by PostScript
  # and full name.
  #
  # What this test was counting instead: Chrome 158's own browser process, which
  # is not sandboxed, asks for "SF Pro Text" twice as it starts, and both are
  # declined. The assertion was "exactly one decline line, of any kind", so it
  # failed with 2 — and would have passed on 1 without the page's lookup ever
  # having happened. Hence the font is named below, and a lookup that never
  # arrives is its own failure, in words, rather than a count of whatever else
  # Chrome happened to ask for.
  #
  # The decision under test is the same one with or without the sandbox: the
  # renderer is the same helper binary at the same path, and its path is all
  # RequesterPolicy reads. The page is a local file we wrote, in a throwaway
  # profile, so nothing here needed the sandbox's protection.
  "$CHROME" --headless --disable-gpu --no-sandbox \
        --user-data-dir=/tmp/ff-selftest-chrome --no-first-run \
        --no-default-browser-check --dump-dom "file://$BWORK/local.html" >/dev/null 2>&1 &
  CHROME_PID=$!
  for _ in $(seq 1 30); do
    grep -q 'miss Manrope' "$BWORK/d.log" && break
    sleep 1
  done
  kill $CHROME_PID 2>/dev/null; wait $CHROME_PID 2>/dev/null
  pkill -f 'user-data-dir=/tmp/ff-selftest-chrome' 2>/dev/null
  # Chrome holds its profile open briefly; rm -rf races it otherwise. Spent here
  # rather than after the checks, with the agent still running, so that a fetch
  # the policy failed to stop has had time to land before we look for it.
  sleep 2
  ASKED=$(grep -c 'miss Manrope' "$BWORK/d.log")
  DECLINED=$(grep -c 'miss Manrope.*declined, Google Chrome' "$BWORK/d.log")
  if [ "$ASKED" = "0" ]; then
    bad "a Chromium local() lookup is declined (Chrome never asked the agent for Manrope in 30s, so this tested NOTHING — see the comment above it)"
  else
    check "$DECLINED of $ASKED" "$ASKED of $ASKED" "a Chromium local() lookup is declined"
  fi
  check "$($BIN list | grep -ci manrope)" "0" "and the font is not downloaded"
  kill $BD 2>/dev/null; wait $BD 2>/dev/null
  rm -rf "$BWORK" /tmp/ff-selftest-chrome
else
  echo "  SKIP  Chrome not installed; browser policy untested"
fi

echo
echo "== document scanning =="
rm -rf "$CACHE"
SCANWORK=$(mktemp -d)
# A PDF that references a font without embedding it: FontDescriptor, no
# FontFile2. Built here rather than checked in so the test has no fixtures.
/usr/bin/python3 - "$SCANWORK/t.pdf" <<'PY'
import sys
w=" ".join(["500"]*95)
objs=[b"<< /Type /Catalog /Pages 2 0 R >>",
      b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
      b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
      ("<< /Type /Font /Subtype /TrueType /BaseFont /Karla-Regular /FirstChar 32 /LastChar 126 /Widths [%s] /FontDescriptor 6 0 R >>"%w).encode(),
      None,
      b"<< /Type /FontDescriptor /FontName /Karla-Regular /Flags 32 >>"]
s=b"BT /F1 36 Tf 72 700 Td (T) Tj ET\n"
objs[4]=b"<< /Length %d >>\nstream\n"%len(s)+s+b"endstream"
out=bytearray(b"%PDF-1.4\n"); offs=[]
for i,b in enumerate(objs,1):
    offs.append(len(out)); out+=b"%d 0 obj\n"%i+b+b"\nendobj\n"
x=len(out); out+=b"xref\n0 %d\n"%(len(objs)+1)+b"0000000000 65535 f \n"
for o in offs: out+=b"%010d 00000 n \n"%o
out+=b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"%(len(objs)+1,x)
open(sys.argv[1],"wb").write(out)
PY
check "$($BIN scan "$SCANWORK/t.pdf" --dry-run 2>/dev/null | grep -c 'Karla-Regular.*would fetch')" "1" "finds a non-embedded font in a PDF"
$BIN scan "$SCANWORK/t.pdf" >/dev/null 2>&1
check "$($BIN list | grep -cE '^  karla-regular  ->')" "1" "scan caches what the app will actually ask for"
# The catalogue filter is what makes iWork scanning usable: without it an empty
# deck yields ~75 false positives and burns the hourly API budget.
check "$($BIN scan "$SCANWORK/t.pdf" --dry-run 2>/dev/null | grep -c 'not on Google Fonts')" "0" "precise formats report only real misses"
rm -rf "$SCANWORK"

echo
echo "== index hygiene =="
# Self-contained: the browser section above leaves the cache empty by design,
# so this has to put something in it rather than inherit from earlier tests.
$BIN fetch Cardo-Regular >/dev/null 2>&1
rm -f "$CACHE/fonts/"*.ttf

# Assert the OUTCOME, not the announcement. This test used to be
# `verify | grep -c dropped` == 1, which passed for a year while verify did
# nothing at all: it removed the keys from its own memory, then persist() merged
# its view *over* the file on disk — and a key you deleted is simply a key you do
# not have, indistinguishable from one you never knew about — so every entry came
# straight back, in memory and on disk. Running it twice printed the identical
# "dropped 62 stale entries" both times.
$BIN verify >/dev/null 2>&1
check "$($BIN verify)" "index is clean" "verify actually drops entries, and stays dropped"
check "$(python3 -c "
import json,os
try:
    d=json.load(open(os.path.expanduser('$CACHE/index.json')))
    print(1 if any('cardo' in k for k in d) else 0)
except Exception: print(0)")" "0" "and the entry is gone from index.json, not just from memory"

# A fetch stages downloads in the cache directory, and Cache.init sweeps stale
# staging — in EVERY invocation, including `untofu --version`. It used to delete
# every .incoming-* it found, so typing `untofu status` while the agent was
# downloading deleted the agent's staging out from under it: the rest of that
# fetch failed silently, fell through to markUnresolved, and told the user a
# perfectly available Google font was commercial. Then stayed quiet for 6h.
mkdir -p "$CACHE/fonts/.incoming-$$-live" \
         "$CACHE/fonts/.incoming-99999-dead" \
         "$CACHE/fonts/.incoming-oldstyle"
$BIN --version >/dev/null 2>&1
check "$([ -d "$CACHE/fonts/.incoming-$$-live" ] && echo 1 || echo 0)" "1" \
      "a live process's staging survives another invocation's sweep"
check "$([ -d "$CACHE/fonts/.incoming-99999-dead" ] && echo 1 || echo 0)" "0" \
      "and staging from a dead process is still swept"
check "$([ -d "$CACHE/fonts/.incoming-oldstyle" ] && echo 1 || echo 0)" "0" \
      "as is staging from before pids were stamped"
rm -rf "$CACHE/fonts/".incoming-* 2>/dev/null

if [ "${1:-}" = "--with-keynote" ]; then
  echo
  echo "== Keynote end-to-end =="
  # The acceptance test: a sandboxed application, in a fresh process, rendering
  # a font that is installed nowhere because the agent handed it over.
  #
  # What this replaced asserted on `font of object text`, which is the name
  # STORED in the deck: with no agent and the font nowhere on the Mac it has
  # still answered with the original name. It also closed `document 1` without
  # saving — Keynote reopens decks from earlier sessions, so that was whichever
  # one came first — and it swapped out the EXIT trap after an `rm -rf` of the
  # real cache, so the fetched fonts and the staged copies were never put back
  # and the Homebrew service stayed stopped.
  #
  # So, in order:
  #   * It does not start if Keynote is already open, and never forces a quit.
  #     Anything Keynote restores by itself is left exactly as found.
  #   * Its agent uses a state directory of its own, beside the real one. Not
  #     under a temp directory: a font served from there has been unusable by
  #     Keynote before, and that costs an evening to rediscover.
  #   * The font is fetched into that directory first, so authoring the deck
  #     needs nothing installed in ~/Library/Fonts.
  #   * The verdict is the font PROGRAM inside the PDF Keynote exports. A subset
  #     drops the name table but carries the hinting tables whole, so
  #     prep/fpgm/cvt being byte-identical to the source file says which font it
  #     is, and no font name is trusted anywhere.
  #   * The same deck is then reopened with the agent stopped, and must NOT
  #     embed that font — otherwise everything above measured a font that was
  #     there all along.
  KFONT="Lobster-Regular"
  KSTATE="$HOME/Library/Application Support/untofu-selftest-keynote"
  KSRC="$KSTATE/fonts/$KFONT.ttf"
  KWORK=$(mktemp -d)
  KDECK="untofu-selftest-$$"
  KAGENT=""
  KOURS=0                     # 1 once this test has started a Keynote of its own
  KSTRAYS="$KWORK/strays"; : > "$KSTRAYS"

  # Which font program a PDF embeds, judged against the file the agent serves.
  cat > "$KWORK/embedded.py" <<'PYEOF'
import re, struct, sys, zlib
def tables(blob):
    count = struct.unpack('>H', blob[4:6])[0]
    found = {}
    for i in range(count):
        tag, _, offset, length = struct.unpack('>4sIII', blob[12 + 16*i:28 + 16*i])
        found[tag] = blob[offset:offset + length]
    return found
source = tables(open(sys.argv[2], 'rb').read())
keys = [k for k in (b'prep', b'fpgm', b'cvt ') if source.get(k)]
if not keys:
    print('source font has no hinting tables to compare'); sys.exit()
pdf = open(sys.argv[1], 'rb').read()
programs = 0
for start in re.finditer(rb'stream\r?\n', pdf):
    raw = pdf[start.end():pdf.find(b'endstream', start.end())]
    try:
        body = zlib.decompress(raw)
    except Exception:
        try:
            body = zlib.decompressobj().decompress(raw)
        except Exception:
            continue
    if body[:4] not in (b'\x00\x01\x00\x00', b'true'):
        continue
    programs += 1
    try:
        embedded = tables(body)
    except Exception:
        continue
    if all(embedded.get(k) == source[k] for k in keys):
        print('same'); sys.exit()
print('different' if programs else 'no font embedded')
PYEOF

  keynote_quit() {
    # A plain quit, and patience. Never `quit saving no`, never a kill: either
    # can cost someone a deck Keynote had restored for them.
    osascript -e 'with timeout of 20 seconds' -e 'tell application "Keynote" to quit' \
              -e 'end timeout' >/dev/null 2>&1
    local waited=0
    while pgrep -x Keynote >/dev/null && [ "$waited" -lt 40 ]; do sleep 1; waited=$((waited+1)); done
    ! pgrep -x Keynote >/dev/null
  }
  keynote_close_ours() {
    # By name AND by the file behind it. A name alone is not ownership.
    osascript >/dev/null 2>&1 <<APPLESCRIPT
with timeout of 30 seconds
	tell application "Keynote"
		repeat with d in (every document whose name is "$KDECK")
			set p to ""
			try
				set p to POSIX path of (file of d as alias)
			end try
			if p contains "/$KDECK.key" then close d saving no
		end repeat
	end tell
end timeout
APPLESCRIPT
  }
  keynote_open_ours() {
    open -a Keynote "$KWORK/$KDECK.key"
    local waited=0
    while [ "$waited" -lt 60 ]; do
      [ "$(osascript -e 'with timeout of 10 seconds' \
             -e "tell application \"Keynote\" to return (exists document \"$KDECK\")" \
             -e 'end timeout' 2>/dev/null)" = "true" ] && break
      sleep 1; waited=$((waited+1))
    done
    [ "$waited" -lt 60 ] || return 1
    sleep 3                     # let it lay the slide out, which is when it asks
  }
  keynote_export() {            # $1 = where to write the PDF
    osascript >/dev/null 2>&1 <<APPLESCRIPT
with timeout of 60 seconds
	tell application "Keynote" to export document "$KDECK" to POSIX file "$1" as PDF
end timeout
APPLESCRIPT
    [ -s "$1" ]
  }
  keynote_cleanup() {
    [ -n "$KAGENT" ] && { kill "$KAGENT" 2>/dev/null; wait "$KAGENT" 2>/dev/null; }
    if [ "$KOURS" = "1" ] && pgrep -x Keynote >/dev/null; then
      keynote_close_ours
      keynote_quit || echo "  note: Keynote did not quit when asked; it has been left running"
    fi
    # Making a deck leaves its untitled original wherever Keynote autosaves new
    # documents — iCloud Drive by default — and Keynote reopens it at the next
    # launch. To the Trash rather than deleted: it is someone's iCloud Drive.
    while IFS= read -r stray; do
      [ -n "$stray" ] && [ -e "$stray" ] || continue
      mv "$stray" "$HOME/.Trash/untofu-selftest-$$-$(basename "$stray")" 2>/dev/null \
        || echo "  note: could not remove the test's own untitled deck: $stray"
    done < "$KSTRAYS"
    rm -rf "$KSTATE" "$KWORK"
  }
  # Added to the suite's restore, not instead of it.
  trap 'keynote_cleanup; restore_prefs; restore_cache; restore_all' EXIT

  keynote_e2e() {
    # Asked for by name, so not being able to run is a failure, not a skip.
    [ -d "/Applications/Keynote.app" ] || { bad "Keynote end-to-end could not run: Keynote is not installed"; return; }
    if pgrep -x Keynote >/dev/null; then
      bad "Keynote end-to-end could not run: Keynote is open. Quit it and run this again — the test starts and quits its own, and will not touch one you are using"
      return
    fi
    # No agent of any kind is running at this point in the suite.
    if [ "$("$SCRATCH_PROBE" "$KFONT" 2>/dev/null | cut -f1)" = "$KFONT" ]; then
      bad "Keynote end-to-end could not run: $KFONT is already available on this Mac with no agent, so serving it would prove nothing"
      return
    fi
    ok "control: $KFONT is not available on this Mac when no agent is running"

    rm -rf "$KSTATE"; mkdir -p "$KSTATE"
    UNTOFU_STATE_DIR="$KSTATE" $BIN fetch "$KFONT" >/dev/null 2>&1
    [ -s "$KSRC" ] || { bad "Keynote end-to-end could not run: could not fetch $KFONT into the test's own cache (network, or the GitHub allowance)"; return; }

    UNTOFU_STATE_DIR="$KSTATE" $BIN run --quiet -v > "$KWORK/agent.log" 2>&1 &
    KAGENT=$!
    local waited=0
    while [ "$waited" -lt 50 ] && ! grep -q 'untofu running' "$KWORK/agent.log" 2>/dev/null; do
      sleep 0.2; waited=$((waited+1))
    done

    # Authored natively, with the agent serving the font. Importing a .pptx is
    # not the same test: Keynote then resolves the typeface as a family among
    # the fonts it can enumerate, and draws Helvetica beside a served file.
    KOURS=1
    local authored
    authored=$(osascript 2>&1 <<APPLESCRIPT
with timeout of 120 seconds
	tell application "Keynote"
		launch
		delay 5
		set d to make new document
		set failure to ""
		try
			tell d to tell current slide
				set t to make new text item with properties {object text:"UNTOFU SELFTEST Hamburgefonstiv"}
				set position of t to {60, 320}
				set width of t to 900
				tell object text of t
					set font to "$KFONT"
					set size to 64
				end tell
			end tell
			delay 1
			save d in POSIX file "$KWORK/$KDECK.key"
			delay 1
		on error msg
			set failure to msg
		end try
		-- Whatever happened above, the document this made is closed here, and
		-- the file behind it reported, so a failure cannot leave a deck open.
		set stray to ""
		try
			set stray to POSIX path of (file of d as alias)
		end try
		close d saving no
		if failure is not "" then return "could not author: " & failure & linefeed & stray
		return stray
	end tell
end timeout
APPLESCRIPT
)
    # `d` is the document this test made, whatever Keynote went on calling it;
    # the file behind it is ours to remove unless it IS the deck we just saved.
    echo "$authored" | grep '^/' | grep -vF "/$KDECK.key" >> "$KSTRAYS"
    if [ ! -e "$KWORK/$KDECK.key" ]; then
      bad "Keynote end-to-end could not run: Keynote would not author the deck ($(echo "$authored" | grep -v '^/' | tail -1))"
      return
    fi
    keynote_quit || { bad "Keynote did not quit after authoring; stopping here rather than forcing it"; return; }
    # Now, not at exit: left in place, Keynote would reopen it beside ours.
    while IFS= read -r stray; do
      [ -n "$stray" ] && [ -e "$stray" ] && mv "$stray" "$HOME/.Trash/untofu-selftest-$$-$(basename "$stray")" 2>/dev/null
    done < "$KSTRAYS"

    # --- a fresh Keynote, the agent running ---
    keynote_open_ours || { bad "Keynote never opened the test deck"; return; }
    local kpid sandboxed
    kpid=$(pgrep -x Keynote | head -1)
    # Checked on the live process: the entitlement says what was asked for, this
    # says what the kernel is enforcing.
    sandboxed=$(python3 -c "
import ctypes, sys
lib = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
print(1 if lib.sandbox_check(int(sys.argv[1]), None, 0) else 0)" "$kpid" 2>/dev/null)
    check "$sandboxed" "1" "the Keynote that reopened the deck is sandboxed"
    check "$(grep -cE "hit +$KFONT +\(pid $kpid\)" "$KWORK/agent.log" | sed 's/^[1-9][0-9]*$/asked/')" "asked" \
          "its request for the font reached the agent"
    check "$(lsof -p "$kpid" 2>/dev/null | grep -cF "$KSRC" | sed 's/^[1-9][0-9]*$/mapped/')" "mapped" \
          "and it mapped the file the agent handed it"
    local verdict="(not exported)"
    keynote_export "$KWORK/served.pdf" && verdict=$(python3 "$KWORK/embedded.py" "$KWORK/served.pdf" "$KSRC" 2>&1)
    keynote_close_ours
    keynote_quit || { bad "Keynote did not quit after the served run; stopping here rather than forcing it"; return; }
    # Keynote sometimes settles on a substitute while it opens, even when the
    # agent answers and the file is mapped: 3 of 8 runs on 27.2.1 on 2026-12-04, with
    # the hit logged and Lobster mapped. A second open uses the font. That is
    # how a user meets it too — reopen the document — so one more open is
    # allowed, and said out loud when it is needed.
    if [ "$verdict" != "same" ]; then
      echo "  note: the first open exported '$verdict'; reopening once, as a user would"
      keynote_open_ours || { bad "Keynote never reopened the test deck"; return; }
      verdict="(not exported)"
      keynote_export "$KWORK/served.pdf" && verdict=$(python3 "$KWORK/embedded.py" "$KWORK/served.pdf" "$KSRC" 2>&1)
      keynote_close_ours
      keynote_quit || { bad "Keynote did not quit after the served run; stopping here rather than forcing it"; return; }
    fi
    check "$verdict" "same" "the PDF it exports embeds that font's own program"

    # --- the same deck, a fresh Keynote, no agent ---
    kill "$KAGENT" 2>/dev/null; wait "$KAGENT" 2>/dev/null; KAGENT=""
    keynote_open_ours || { bad "Keynote never opened the test deck for the control"; return; }
    kpid=$(pgrep -x Keynote | head -1)
    check "$(lsof -p "$kpid" 2>/dev/null | grep -cF "$KSRC")" "0" \
          "control: with the agent stopped, Keynote maps nothing of the agent's"
    if keynote_export "$KWORK/control.pdf"; then
      check "$(python3 "$KWORK/embedded.py" "$KWORK/control.pdf" "$KSRC" 2>&1)" "different" \
            "control: and the same deck exports with some other font"
    else
      bad "Keynote would not export the control deck to PDF"
    fi
    keynote_close_ours
    keynote_quit || bad "Keynote did not quit after the control run; it has been left running"
  }
  keynote_e2e
  keynote_cleanup
  KOURS=0; KAGENT=""
  trap 'restore_prefs; restore_cache; restore_all' EXIT
fi
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
