# Releasing AgentHorde

Everything a tag does, what CI checks before it does it, and the secrets that
decide whether the artifacts are trusted or merely built.

## Two version numbers, deliberately

**The app version** — `pubspec.yaml`'s `version:` line, `X.Y.Z+N`. It names a
build of the Flutter app: what the About screen and the artifact file names say,
and what Android's `versionCode` (`N`) and `versionName` (`X.Y.Z`) become.

**ADSM's version** — `VERSION` in `host/adsm/protocol.py`, currently `0.7.x`,
mirrored by `kRequiredAdsmVersion` in `lib/services/adsm_version.dart`. It names
the *daemon that runs on your hosts*. The two have nothing to do with each
other and must never be made to match: the app's number moves when the app
ships, ADSM's moves when the host code changes.

### Why ADSM's number must bump on behaviour-only changes

The app uploads `host/adsm/` to a host **only when the host reports a version
older than `kRequiredAdsmVersion`**. A host already on the current number is
"up to date" by definition and never receives new code — so a fix that adds no
RPC, only better behaviour, reaches nobody unless the number moves.

This has gone wrong repeatedly, and always reads as something else:

- `chats.fork` shipped against an unbumped version and every provisioned host
  answered it with `-32601`; the feature looked dead.
- `archon.relay` shipped while both sides read `0.7.2`, so hosts at `0.7.2`
  were judged current. Archon then reported "no route", which reads as "no app
  is connected" rather than "this host is stale".
- All four of 2026-12-18's incident fixes were behaviour-only (the idle reaper,
  the daemon sweep, the journal position, the session id surviving a cancel).
  Each needed its own bump for exactly that reason.

`test/adsm_version_sync_test.dart` enforces the mechanical half of this: the
two numbers must agree, every module on disk must be in the app's assets, in
`_bundledAdsmFiles` (the upload list) and in `scripts/install-adsm.sh`'s fetch
loop, and `methodsByVersion` must still describe the daemon's dispatch. It
cannot enforce the judgement call — *did the host's behaviour change?* — so
make it yourself, and when in doubt bump.

### Where the app's number comes from

| Build | `build-name` | `build-number` |
|---|---|---|
| Tag `vX.Y.Z` | `X.Y.Z`, from the tag | the workflow's `run_number` |
| `workflow_dispatch` on a branch | `pubspec.yaml`'s | the workflow's `run_number` |
| Local `flutter build` | `pubspec.yaml`'s | `pubspec.yaml`'s |

The release workflow resolves both once (the `version` job) and passes
`--build-name` / `--build-number` to **every** `flutter build`, so pubspec's
line is never what a release reports. A non-`vX.Y.Z` tag fails the job rather
than silently producing a build named after a string `--build-name` rejects.

`pubspec.yaml` therefore only names local builds. Keep it at the version in
development (the next tag) with the build number of the last CI release, so a
local build sorts just below the next real one. It read `0.1.0+1` across four
released tags, which is how every APK came to claim `versionCode` 1 — a
versionCode that never moves means Android cannot tell an update from a
reinstall.

## Cutting a release

```bash
# 1. Bump ADSM if host/adsm changed at all — see above.
# 2. Bump pubspec's version: to the tag you are about to cut.
# 3. Land both through a PR; CI must be green.
git tag v0.1.4
git push origin v0.1.4
```

The tag runs `.github/workflows/release-desktop-ios.yml`, which:

1. calls `ci.yml` (analyze, `flutter test`, host pytest) — **nothing builds
   until that passes**, where a tag used to publish straight from unverified
   code;
2. resolves the version;
3. builds Android, macOS, Windows, Linux and unsigned iOS in parallel, each
   artifact named `AgentHorde-<version>-<build>-<platform>.<ext>`;
4. signs and notarizes the macOS app *if* the Apple secrets are present;
5. publishes a GitHub release whose body tells the truth about what the
   artifacts are — including the `xattr` workaround when macOS is not
   notarized, and the uninstall-first note when Android's signing key changed.

`workflow_dispatch` builds and uploads artifacts but publishes no release.

## What CI checks

`.github/workflows/ci.yml` runs on every pull request, on pushes to `main`, and
as the gate inside the release workflow. Two jobs, a few minutes total:

- **Flutter** — `flutter analyze`, then `flutter test`.
- **Host** — `cd host && PYTHONPATH=$GITHUB_WORKSPACE python -m pytest -q`
  (`host/adsm/tests` has no `__init__.py`, so running from `host/` with the
  repo root on `PYTHONPATH` is what makes both `import adsm…` and `import
  host…` resolve). Test runner pinned in `.github/requirements-dev.txt`; ADSM
  itself has no third-party dependencies on purpose.

### The analyzer baseline

Errors always fail. Infos and warnings are counted and compared to the first
line of `.github/analysis_baseline.txt`:

- **more** than the baseline → fail. Fix the new issue; don't raise the number.
- **fewer** → pass with a notice asking you to lower the baseline in the same
  commit.

The tree carried 36 issues when CI was wired up, so `--fatal-infos` would have
made CI red on arrival and the first thing anyone did would have been to switch
it off. A count ratchet gets the same protection against *new* issues without
demanding the cleanup first.

CI does **not** run `dart format --set-exit-if-changed`: the repo has never
been formatted wholesale, so it would fail on ~120 files of pure line-wrapping
churn. Don't "fix" that by reformatting the repo.

## Secrets

All optional. Every build works without them — it just produces artifacts
nobody should trust.

| Secret | Used by | Without it |
|---|---|---|
| `ANDROID_KEYSTORE_B64` | Android | APK is **debug-signed** |
| `ANDROID_KEYSTORE_PASSWORD` | Android | ″ |
| `ANDROID_KEY_ALIAS` | Android | ″ |
| `ANDROID_KEY_PASSWORD` | Android | ″ |
| `ANDROID_DEBUG_KEYSTORE_B64` | Android | legacy fallback; only read when no release keystore is configured |
| `MACOS_CERT_P12_B64` | macOS | app stays **ad-hoc signed**; downloads are quarantined |
| `MACOS_CERT_PASSWORD` | macOS | ″ |
| `APPLE_ID` | macOS | signed but **not notarized** (still quarantined) |
| `APPLE_APP_PASSWORD` | macOS | ″ |
| `APPLE_TEAM_ID` | macOS | ″ |

All four Android values must be set together, or the job warns and falls back.
Same for the two macOS certificate values, and notarization additionally needs
all three Apple ones.

### Android: generating the keystore

Release builds used to reuse `signingConfigs["debug"]` — the stock debug
identity (alias `androiddebugkey`, store password `android`, DN
`CN=Android Debug`). The private key is generated per machine, so it was never
a *publicly known* key, but it pinned the project's entire update identity to a
throwaway whose unlock material is a documented constant, with no rotation
story: lose that one file and nobody can ship an update that installs over an
existing AgentHorde. Play Store refuses debug-signed uploads outright.

Generate a real one (PKCS12, not the deprecated JKS format), keep it somewhere
you will still have in five years, and never commit it — `android/.gitignore`
already covers `*.jks`, `*.keystore` and `key.properties`:

```bash
keytool -genkeypair -v \
  -keystore agenthorde-release.p12 -storetype PKCS12 \
  -keyalg RSA -keysize 4096 -validity 10000 \
  -alias agenthorde \
  -dname "CN=AgentHorde, O=AgentHorde, C=NL"

base64 -i agenthorde-release.p12 | tr -d '\n' | pbcopy   # → ANDROID_KEYSTORE_B64
```

Set `ANDROID_KEY_ALIAS=agenthorde` and both passwords to what `keytool` asked
for (PKCS12 uses one password for store and key; set both secrets to it).

To build signed locally, either export the same four variables with
`ANDROID_KEYSTORE_PATH` pointing at the file, or write `android/key.properties`:

```properties
storeFile=/absolute/path/to/agenthorde-release.p12
storePassword=…
keyAlias=agenthorde
keyPassword=…
```

With neither, `android/app/build.gradle.kts` falls back to the debug keystore
and prints a loud notice (via `logger.error`, because `flutter build apk`
filters Gradle's warnings out of its own output entirely).

**Migration:** changing the signing key changes the APK's signature, so the
first release-signed build will not install over a debug-signed one — Android
refuses the update. Uninstall first. Chats survive: they live in each host's
`~/.agentdock` catalog, and the app re-pulls them on connect.

### macOS: signing, notarization, and the quarantine note

`macos/Runner.xcodeproj` pins `CODE_SIGN_IDENTITY = "-"` — ad-hoc. That's the
right default for a laptop build (no certificate needed) and useless for
distribution: anything downloaded through a browser carries
`com.apple.quarantine`, and Gatekeeper rejects an ad-hoc bundle as *"damaged
and can't be opened"*. "Unzip and open AgentHorde.app" has never worked for
anyone who followed it literally.

The workflow therefore signs *after* the build rather than changing the
pbxproj, so local builds keep working with no certificate installed. With
`MACOS_CERT_P12_B64` + `MACOS_CERT_PASSWORD` it imports the Developer ID
certificate into a throwaway keychain and re-signs with
`--options runtime --timestamp` and the existing
`macos/Runner/Release.entitlements` (no sandbox, `allow-jit`); with the three
Apple secrets it then submits to `notarytool --wait` and staples the ticket, so
the download opens with no round-trip and no warning.

Get the inputs by:

1. exporting your *Developer ID Application* certificate from Keychain Access
   as a `.p12` → `base64 -i cert.p12 | tr -d '\n'` → `MACOS_CERT_P12_B64`, its
   export password → `MACOS_CERT_PASSWORD`;
2. creating an **app-specific password** at appleid.apple.com →
   `APPLE_APP_PASSWORD`, with your Apple ID → `APPLE_ID` and the team's ID
   (Developer portal → Membership) → `APPLE_TEAM_ID`.

Until then the release body carries the workaround, because an un-notarized
build with no instructions just looks broken:

```bash
xattr -dr com.apple.quarantine /Applications/AgentHorde.app
```

The macOS and iOS bundles are archived with `ditto -c -k --keepParent`, not
`zip -r`: a `.app` contains symlinked framework versions and `zip` follows
them, which bloats the archive and breaks the signature.

## Local builds and the `binaries/` swap

`binaries/` (gitignored) holds the build the user actually runs:
`AgentHorde.app`, `AgentHorde-release.apk`, and `.prev` / `.prev2` of each.

**Quit the app before replacing `AgentHorde.app`.** A running bundle is
mid-execution; swapping it under itself gives a half-replaced app. And back the
database up first, because it is the one thing not reproducible from a host:

```bash
sqlite3 ~/Documents/agentic_phone.db ".backup ~/Documents/agentic_phone.db.bak"
```

`binaries/.swap-on-quit.sh` automates the ordering: it polls the running app's
pid, and once it exits rotates `AgentHorde.app` → `.prev` → `.prev2`, moves the
staged `AgentHorde-new.app` into place, and appends the commit and ADSM version
to `.swap.log`. Stage the new bundle as `AgentHorde-new.app`, write the script
with the current pid, and run it detached.

The `.prev` copies exist so a bad build is one `mv` from being undone — which
is also why `onDowngrade` and migration rollback matter (see the review): going
back a build means going back a schema.

## Known limitations

**Background on iOS is not background on Android.** Android holds a real
foreground service (`FOREGROUND_SERVICE_DATA_SYNC`, a persistent notification,
wake and wifi locks) so the SSH bridge survives leaving the app. iOS declares
only `UIBackgroundModes: [fetch]` — opportunistic, OS-scheduled, minutes to
hours apart, and nothing like a held socket. `BackgroundKeepAlive` calls the
same plugin on both platforms and the "Run in background" switch looks
identical, but on iOS the app is suspended shortly after it leaves the
foreground and the bridge drops.

This is deliberate: the entitlements that would hold a socket open
(`voip`, `audio`) are not honestly ours and App Review treats them accordingly.
The recovery path is what carries it instead — reconnect re-subscribes to ADSM,
and `transcript.index`/`transcript.fetch` (ADSM 0.7.18) pull back the turns the
host recorded while the device was away. The agent keeps working on the host
the whole time; only the phone's live view stops.

Do not "fix" this by declaring background modes the app does not use.
