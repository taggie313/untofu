# untofu

Supplies missing fonts to any macOS application, on demand, instead of letting it
complain.

Open a document whose fonts you don't have and macOS substitutes Helvetica and
shows you a dialog asking which replacements you'd like. untofu sits under
that: it answers the font request itself, fetching the font from Google Fonts and
handing it to the asking application.

```
$ untofu install
$ open SomeDeck.key
   ... banner: "Fetched 3 missing fonts — Karla, Rubik, and Lora"
```

It is a background launchd agent. No Dock icon, no menu-bar item, no window. It
is invisible until it has something to say.

**The name.** *Tofu* is the typographer's word for `□`, the blank box a renderer
draws when it has nothing to set a character in. macOS does not literally draw
tofu for a missing font — it silently substitutes something else and then asks
you to choose a replacement — but it is the same failure wearing a politer face,
and this removes it. The icon is that box with a real letter standing in it.

## Install

```bash
brew tap taggie313/tap
brew trust taggie313/tap
brew install untofu
brew services start untofu
```

`brew trust` is required by Homebrew 6 for any third-party tap; the install is
refused without it.

Or from source:

```bash
swift build -c release
./.build/release/untofu install
```

`install` copies the binary to `~/Library/Application Support/untofu/bin/` and
registers a login agent, so a later `swift build --clean` or a moved checkout
won't silently break it. Use one mechanism or the other, never both — two agents
sharing one cache race over it, so `install` refuses when a Homebrew-managed
service is loaded and `untofu status` reports each of them.

```
untofu status             hook availability, agent state, cache size
untofu fetch <PSName>     resolve and cache one name now
untofu list               list cached faces
untofu local              fonts on this Mac that no application has registered
untofu folders            which locations are read vs served from the record
untofu explain <PSName>   how a name is classified, without fetching anything
untofu update             check whether a newer untofu exists
untofu suppressed         fonts you asked not to be told about
untofu unsuppress [name]  start being told about them again
untofu verify             drop index entries whose file has gone missing
untofu uninstall          stop and remove the agent
untofu notify-test        post a sample banner
```

## How it works

macOS has a system-wide hook for exactly this:

```c
CFRunLoopSourceRef CTFontManagerCreateFontRequestRunLoopSource(
    CFIndex sourceOrder,
    CFArrayRef (^createMatchesCallback)(CFDictionaryRef attributes, pid_t pid));
```

Register the source on a runloop and the block fires whenever *any* process asks
CoreText for a font it cannot resolve, carrying the requested PostScript name and
the requesting PID. Whatever you return is used.

Two things about it are not in the documentation:

**The block must return an array of `CFURL`, not `CTFontDescriptor`.** The header
says only `CFArrayRef`. Returning descriptors crashes inside `libFontRegistry`:

```
-[__NSCFType baseURL]: unrecognized selector sent to instance
  ... _CFURLHasFileURLScheme
  ... XTIssueSandboxExtensionsForURLs
  ... -[TFontProviderHandler callFontProvider:]
```

**That crash also explains why this works at all.** CoreText walks the returned
URLs and issues *sandbox extensions* for each one to the requesting process. That
is what lets a sandboxed application read a font file it was never granted access
to — which is the whole ballgame, since the apps that show you this dialog are
sandboxed.

### Cache-first, always

The callback runs on the provider's runloop with the requesting application's
text layout blocked behind it. Doing a network fetch there would hang the app
mid-open. So:

- **Hit** — in-memory dictionary lookup, return the path, no dialog, no delay.
- **Miss** — return "no" immediately, then resolve, download, verify and cache on
  a background queue. The document that triggered it still renders with a
  substitute; every later open of anything using that font is a hit.

That first miss is by design and is the reason the notification says "reopen the
document".

### Fonts already on the disk

A font being "missing" usually does not mean the bytes are absent. It means no
one registered them:

- Microsoft Office ships **251 faces inside its application bundles** — Calibri,
  Cambria, Aptos, the lot — and registers them privately. Word can set Calibri;
  Keynote cannot see it.
- Office writes fonts it downloads on demand into a **cloud font cache** under
  its group container.
- Adobe syncs activated Adobe Fonts into **CoreSync**, as hidden files with
  numeric names, resolvable only by Adobe applications.
- And there is the font you downloaded and never double-clicked.

untofu indexes those at startup — reading the real PostScript names out of each
file, never trusting the filename, which is the only way the Adobe stash is
usable at all — and serves the path straight back to CoreText:

```
$ untofu local
Microsoft Office — 544 face(s)
Adobe Creative Cloud — 33 face(s)
Office cloud fonts — 4 face(s)
```

This is the only path fast enough to fix the document that asked. A fetch cannot
be: the request has to be declined while the download runs. The local index is
built before the first request arrives, so a local hit is answered synchronously
and the document renders correctly the first time, with no reopen.

The agent also watches that record. It used to learn about a change only by
being signalled, and twice that failed in the same silent way — once because the
pid file lives in the cache directory and was cleared along with it, once because
the test suite restored the files with no way to say so. Both times `untofu
status`, a fresh process reading from disk, reported the truth while the running
agent went on serving a stale index. It is polled rather than watched with a
`DispatchSource`: modifying a file in place does not change its directory, so a
vnode watch sees creates and renames but misses a plain `cp` over an existing
file, which is exactly the case that caused the bug.

That claim only holds because the index is cached. Those stashes are **1.35 GB
across ~690 files**, and reading them all takes 0.13s warm but **34 seconds on
the first run after a boot** — which is precisely the run that races the user's
first document. Parse results are stored in `local-index.json` against each
file's size and modification date, so the read happens once per file ever rather
than once per login; later starts read no font bytes at all. `untofu local`
reports which of the two just happened, and `--rebuild` forces the long way.

Where several files answer to the same name — and they do, because every face in
a family carries the family name — the closest to regular upright wins, scored on
the OS/2 weight axis. Without that, asking for "Calibri" gets you whichever file
the directory listed first, and a document that silently comes out in italic.

**The agent never opens a folder macOS gates.** Three of those locations sit
behind TCC — Office's cloud cache, Adobe's CoreSync directory, and `~/Downloads`
— so reading them makes macOS interrupt with *"untofu would like to access files
in your Downloads folder"*. A background agent with no window provoking that is
the kind of unexplained dialog this tool exists to remove.

Asking permission once would be fine if the answer stuck. It does not: the agent
re-prompted on a later restart of the very same installed binary. So the walk and
the serve are separated.

```
untofu folders --allow      you run it; it reads those folders and records what is there
untofu folders --rescan     re-read them, after installing something new
```

The agent then serves those fonts **from the record, without ever opening the
directories**. Which works because a font provider does not need access to the
file it names — the requesting application reads it, through the sandbox
extension CoreText issues for the returned URL.

That is measured, not assumed. Calibri's own glyph data, renamed so no existing
system mapping could interfere and served out of a gated directory by a provider
with no access to it, rendered in Keynote byte-identically to the installed font:

```
reference   font genuinely installed        3876B  sha:2f1ec69c60d6
baseline    font absent, no agent           6656B  sha:e106a38dd373
test        agent serving, never opened it  3876B  sha:2f1ec69c60d6
```

**With one exception: another application's container.** Seen on macOS 27.2.1: the
system will not issue that sandbox extension for a file inside, say, Office's
group container unless the application asking — or the agent — already has
permission to read it. It does not prompt and it does not fail loudly: the agent
is told nothing and the application quietly gets a substitute. So `untofu folders
--allow` copies fonts it finds in a container into untofu's own directory
(`~/Library/Application Support/untofu/staged`), and the agent serves the copy. A
rescan keeps the copies in step, deleting any whose original is gone, and
`untofu folders --deny` removes them all. A record made by an older version is
not served from in place; `untofu status` says when a rescan is owed.

`untofu folders` lists which locations are read directly and which are served
from the record.

Whether a font bundled with one application may be used by another is a question
for that font's licence, not for this tool. `untofu local` shows exactly what
would be served and where each face came from; `--no-local` turns the whole thing
off.

### Knowing it is working

An agent with no Dock icon, no menu bar and no window until something needs
saying gives you nothing to notice. `untofu stats` is the answer:

```
$ untofu stats
Since 15 August 2026:

  159      served from fonts already on this Mac
  101      served from the fetch cache
  50       fetched from Google Fonts
  49       asked for and genuinely not obtainable

  260 font requests answered that would otherwise have rendered in a substitute.
```

Counted, not parsed. The log holds the same history, but reading numbers back
out of prose means a reworded line silently becomes a wrong total — the first
attempt read `local index: 581 unregistered face(s)`, a startup report, as 581
documents helped. The counters live in `stats.json` beside the cache, are
flushed at most every thirty seconds, and go nowhere.

Installs that predate counting recover a starting total from the log once, and
say so, because "0" would be both wrong and the opposite of the point.

The same one-line total appears at the foot of the two windows untofu already
draws — the "fetched these" message and the "couldn't find this" panel. It does
not get a window of its own, which would be exactly the interruption this tool
exists to remove.

### Resolution and verification

A PostScript name is turned into candidate family slugs — `RalewayRoman-Regular`
becomes `raleway` (the `Roman` grouping token is not part of the family name)
before `ralewayroman` — and looked up under `ofl/`, `apache/` and `ufl/` in the
[google/fonts](https://github.com/google/fonts) repository. Variable fonts are
tried first, since one `Family[wght].ttf` usually carries the entire family.

Nothing is cached until the downloaded file is parsed and proven to answer to the
exact PostScript name that was requested. This matters more than it looks:

- Google's Raleway answers to `RalewayRoman-Regular`, a name that exists only as
  a variable-font *named instance*. The file's own `name` table says
  `Raleway-Thin`. Other builds of the same family answer to `Raleway-Regular`.
  Matching on family name alone caches a file that will never satisfy the
  request, and it fails silently.
- Conversely, some variable fonts omit the optional `postScriptNameID` on their
  instances entirely — Lora does — while CoreText will still happily instantiate
  those weights from the file. So the verifier also indexes the conventional
  `Family-Style` spelling, or it would reject a file that genuinely works.

One download indexes every face it can answer to. Fetching `RalewayRoman-Regular`
indexes 18 names, including the `Raleway-*` aliases, so a document built against a
differently-named build of the same family hits the same cached file.

## Verification record

Measured on macOS 26.0 (Darwin 25.5.0), Apple Swift 6.3.3, 2026-08-14.

| Claim | Evidence |
| --- | --- |
| The hook still fires | Callback received `NSFontNameAttribute = Lora-Regular` with the requesting PID |
| It can supply an uninstalled font | `Lora-Regular` resolved from a file in `/tmp`, installed nowhere |
| Sandboxed hardened apps use it | Keynote (`flags=0x12000(library-validation,runtime)` + `com.apple.security.app-sandbox`) requested by PID and rendered the font |
| Without it, the same document substitutes | Control run with the provider stopped: `Helvetica` |

Measured again on macOS 27.2.1 (26B131), untofu 0.4.11, 2026-11-20. Every font
named was installed nowhere, and each application was confirmed sandboxed while
it ran, not just from its entitlements.

| Claim | Evidence |
| --- | --- |
| Keynote still uses it | Keynote 14.5 reopened a native deck set in `Lobster-Regular`: `hit Lobster-Regular` logged with Keynote's PID, the cache file mapped into the process, the slide drawn in Lobster |
| PowerPoint still asks | PowerPoint 16.115 requested `Calibri`, `SegoeUI` and `Pacifico-Regular` by PID, and mapped the Calibri files it was served |
| Apple's built-in sandboxed apps no longer ask | Preview (a PDF) and TextEdit (an RTF) made no request and drew a substitute, even with the font already cached. `sips` and `textutil`, unsandboxed, did ask for the same two files |

Not shown that day: PowerPoint drawing a font only untofu could supply. It asks
only for families it knows, and the one tried, Pacifico, it also fetches for
itself as an Office cloud font. Pages and Numbers were not run. Why Preview and
TextEdit stopped asking is not established; the sandbox alone is not the reason,
since Keynote and PowerPoint are sandboxed too.

Code injection into iWork is not a viable alternative: library validation plus
hardened runtime means no `DYLD_INSERT_LIBRARIES` without disabling SIP and AMFI
machine-wide. This hook is the sanctioned path.

### Application compatibility

Each of these was tested by authoring a document against a font, removing that
font from the system, and opening the document with untofu running. The
macOS 27.2.1 entries used generated documents naming a font that was never
installed.

| Application | Consults the hook | Notes |
| --- | --- | --- |
| Keynote | yes | Rendered `Lora-Regular` with the font installed nowhere; `Lobster-Regular` likewise on macOS 27.2.1 |
| Preview | yes on macOS 26.0, **no on 27.2.1** | Non-embedded `/BaseFont /Karla-Regular` in a PDF then; the same kind of PDF made no request on 27.2.1 |
| **TextEdit** | **no on 27.2.1** | An RTF naming `Lobster-Regular` made no request; not tested on earlier systems |
| PowerPoint | yes | Asks by PostScript name even when the file says `typeface="Karla"`; still asks on macOS 27.2.1 |
| **Adobe Acrobat** | **no** | Opened the same PDF and made no font request at all |

Acrobat is the interesting failure. It has its own font engine and multiple-master
substitution and never asks CoreText, which is presumably why Adobe built font
activation *into* their applications rather than relying on the system. untofu
cannot help inside Acrobat; use Adobe Fonts there.

PowerPoint is the interesting success, and it shapes two design choices. It
requests fonts as a bare family name with no style for theme fonts, so matching
only PostScript names would reject the very file that satisfies the request. And
opening any `.pptx` asks for Calibri, Aptos and Segoe UI, none of which will ever
be on Google Fonts — hence the proprietary-family list, which declines those in
about ten milliseconds with no network traffic and, importantly, without telling
the user about fonts they can do nothing about.

### Browsers get the cache read-only

Browsers reach this hook too, and fetching for them is wrong. They are declined
by default: a cache **hit** is still served, because that costs nothing and
touches no network, but a **miss** never becomes a download and never opens a
dialog. `--fetch-for-browsers` turns that off.

Apps built on Electron count as browsers here. Claude, Slack and VS Code render
their windows as web pages in a process called `<App> Helper (Renderer)`, and
that process asks for whatever a page's CSS names, exactly as Chrome does.
Before 0.4.12 they were treated as ordinary apps, and they raised 8 of the 13
"couldn't find" dialogs logged between September and November 2026.

The mechanism is narrower than it first appears, and worth stating precisely
because the obvious guess is wrong. A plain `font-family` stack does *not* reach
this hook — that is resolved by matching against already-enumerated families.
What does reach it is:

```css
@font-face { font-family: "Product Sans"; src: local("Product Sans"), url(...); }
```

`local()` is an explicit by-name lookup, which is exactly what the hook
intercepts. It is the standard trick for "use the installed copy if the visitor
happens to have one, otherwise download it", so it is everywhere.

Measured rather than assumed, when this was first written: **Chromium fired the
hook for `local()`; Safari/WebKit did not.** A plain font stack fired it in
neither. So on a Chromium browser, every site offering a `local()` fallback
asked the system for that font by name — and the page rendered perfectly well
when the answer was no, because the `url()` source is sitting right there.

**Seen on macOS 27.2.1 (2026-11-20): a renderer inside Chrome's sandbox no
longer gets that far.** Headless Chrome 158, Chrome for Testing 151 and
chrome-headless-shell 151 each loaded a page with a `local()` source, and the
agent was never asked for it. Chrome 158 in an ordinary window was the same:
twenty seconds on screen, nothing from the page, and its text in the fallback
face even where the font was already in the cache. Started with `--no-sandbox`,
all of them asked, from the renderer, and were declined; the windowed one was
also handed the cached font, and drew it. 151 is older than the Chrome 152 the
test suite was calibrated on, so a newer Chrome is not what changed. That leaves
the system as the suspect, but by elimination only: nothing was run on an older
macOS. Not re-measured on 27.2.1: other Chromium browsers, Safari. The policy
stays as it is, and `scripts/selftest.sh` now has to start Chrome with
`--no-sandbox` to exercise it at all.

Three reasons a browser's lookup, wherever one does arrive, must not become a
fetch:

- It is traffic and downloads for pages that never needed them.
- Unobtainable brand fonts pop a dialog at someone who is only browsing. Google
  properties ask for `Product Sans`, which nobody can obtain.
- Every unresolved name becomes a GitHub API call. Left unchecked, untofu
  quietly leaks the shape of your browsing to a third party. This is the reason
  the default is off rather than a matter of taste.

`untofu policy <pid>` reports how any given process would be treated.

Run the regression suite with `./scripts/selftest.sh`, or
`./scripts/selftest.sh --with-keynote` to include the full end-to-end: it
authors a Keynote deck in a font installed nowhere, reopens it in a fresh
Keynote, and checks which font program Keynote embeds when it exports to PDF,
then repeats that with untofu stopped. It will not start while Keynote is open,
and it closes no document it did not create.

### When it cannot help

Some fonts are simply not obtainable, and a silent failure is the one case where
the user genuinely needs telling: the document has already substituted something
and nothing on screen explains why. So untofu draws a panel naming the font and
the application that asked for it, with somewhere to look.

It is a floating panel, not a modal alert — you are in the middle of reading a
document, and this is a remark about what you are reading rather than a demand
for the keyboard. Misses are coalesced, so a deck referencing eight private
corporate fonts produces one panel rather than eight, and "don't tell me about
this font again" is permanent (`untofu suppressed` lists them, `untofu
unsuppress` clears them).

Names that could never be found are never reported at all. Opening any Office
document asks for Calibri, Aptos and Segoe UI; a PDF asks for the base-14. Those
are matched against a list of families known to be unobtainable and dropped in
silence, because a dialog about a font you can do nothing about is worse than no
dialog. The match runs in whole words from the start of the name, so `Aptos
Display` and `Segoe UI Semibold` are caught along with their parents — and the
google/fonts catalogue gets a veto, so `Courier Prime`, a real family that merely
begins with an unobtainable one, is not swept up with them.

### Nothing is sent anywhere unless you press something

untofu contacts three servers and only three: google/fonts to fetch a font,
GitHub's API to look one up, and — if you ask it to — untofu.elusive.net.

**Reporting a miss.** The panel has a *Report this…* button. It shows the exact
JSON before sending it:

```json
{
  "app": "com.apple.iWork.Keynote",
  "font": "Aptos Display",
  "found_locally": false,
  "macos_version": "26.0.0",
  "untofu_version": "0.2.1"
}
```

No document name, no file path, no user or machine identifier, nothing that ties
two reports to the same person. `found_locally` is there because a miss where a
copy *was* on the disk is a different bug from one where nobody publishes the
font, and only that field tells them apart.

**Update checks.** Off. An update check is a request to a server disclosing that
this Mac runs this tool, and a font agent has no business making it unasked.
The "couldn't find this font" dialog has a *Check for Updates* button that runs
one check because you pressed it, and `untofu update` does the same from the
shell. The other dialogs do not carry it — a success message and a send/cancel
confirmation are not the place for it. You are asked once,
90 seconds after first launch, whether it may also happen on its own; declining
costs nothing but the automatic part. `untofu status` reports which you chose.

## Limitations

**The API is deprecated.** `CTFontManagerCreateFontRequestRunLoopSource` has been
marked `CT_DEPRECATED(macos(10.6, 11.0))` with "This functionality will be removed
in a future release" since macOS 11. It still works on macOS 26, fifteen releases
later, but its removal is the expected end of this tool's life. When that happens
`untofu run` exits with a clear message and code 3, and missing fonts behave
exactly as they did before — nothing breaks, the tool just stops helping.

**Google Fonts only.** Commercial fonts will not resolve, correctly. If you have
a licensed font, install it the normal way. When a font can't be found, untofu
explains why and offers somewhere to look — Adobe Fonts, MyFonts, Fontspring,
WhatTheFont — or copies the name to your clipboard. Suppress that with
`--no-dialog`.

**Not every application asks.** Adobe Acrobat resolves fonts internally and never
consults the system hook, so untofu is invisible to it. See the compatibility
table above.

**GitHub rate limit.** Directory listings use the unauthenticated GitHub API at 60
requests/hour. Set `GITHUB_TOKEN` to raise it. Failed names are negatively cached
for six hours so a document full of unavailable corporate fonts doesn't hammer it.

**Notifications borrow another identity.** Banners are posted via `osascript
display notification`, which attributes them to whichever bundle osascript posts
under, rather than to untofu. Using `UNUserNotificationCenter` instead would
require becoming a bundled, signed application — and a permanent Dock or menu-bar
presence — for something that fires a handful of times a year. If banners never
appear, check System Settings → Notifications → Script Editor. Run with `--quiet`
to disable them.

## License

MIT. See [LICENSE](LICENSE).

Fonts fetched by this tool carry their own licenses — everything under
`google/fonts` is OFL, Apache 2.0 or UFL. untofu downloads and caches them
for your own use; it does not redistribute them.
