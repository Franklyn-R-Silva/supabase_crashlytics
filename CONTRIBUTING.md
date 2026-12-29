# Contributing to supabase_crashlytics

Thanks for stopping by. supabase_crashlytics has one maintainer, so every
bug report, question and pull request helps, and none of them has to be
perfect: a two-line issue is enough to start.

- **Something broke, or you want a feature?**
  [Open an issue](https://github.com/Franklyn-R-Silva/supabase_crashlytics/issues/new/choose).
  Only "what happened" and one checkbox are required.
- **A question, or not sure it is a bug?** Ask in
  [Discussions](https://github.com/Franklyn-R-Silva/supabase_crashlytics/discussions/categories/q-a).
- **Want to write code or docs?** Pick an issue labelled
  [`good first issue`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/labels/good%20first%20issue)
  or [`help wanted`](https://github.com/Franklyn-R-Silva/supabase_crashlytics/labels/help%20wanted),
  and leave a comment saying you are on it so nobody duplicates the work. An
  idea of your own is welcome too.
- **A small fix you'll make yourself?** No issue needed: open the pull request
  directly and describe the problem in it.
- **A new feature or a change to the public API?** Open an issue first, so we
  can agree on the approach before you spend the time.

Please be kind ([Code of Conduct](CODE_OF_CONDUCT.md)), and report security
problems [privately](SECURITY.md), not in an issue.

## Your first contribution in 5 minutes

You need Git and **Flutter 3.35 or newer**: the oldest version `pubspec.yaml`
supports, and CI checks it. Any current stable works. The SQL tests also need
**Docker**, and the tests of the C signal handler **clang** and **python3**
(on Linux).

```sh
# Fork the repository on GitHub, then:
git clone https://github.com/<your-user>/supabase_crashlytics.git
cd supabase_crashlytics
flutter pub get

# The Dart suite: a fake ingest, no project, device or emulator
flutter test

# The SQL suite: a throwaway Postgres 17 container, always removed afterwards
tool/test_sql.sh

# The C signal handler, built and run on this machine: plain, with
# AddressSanitizer and with the frame-pointer unwinder of arm64
tool/test_native.sh

git checkout -b fix/short-description
```

To try the package against a real Supabase project, see
[example/README.md](example/README.md).

Make the change, add a test next to similar ones (see [Tests](#tests)), push
the branch and open a pull request. That's it: CI runs every other check.

### Before you push

These catch nearly everything CI does (the full list is in
[What CI checks](#what-ci-checks)):

```sh
dart format .                  # auto-format
flutter analyze --fatal-infos  # static analysis; infos fail the build
flutter test                   # the Dart suite
tool/test_sql.sh               # the SQL suite, if you touched supabase/
tool/test_native.sh            # the C suite, if you touched src/
```

### After you open the pull request

- **First PR here?** GitHub holds the CI run until the maintainer approves it.
  That is GitHub's default for forks, not a judgement on your change.
- **CI goes red and you don't know why?** Say so in the PR. Help is part of the
  review.
- **No version bump, no changelog entry needed.** Both are written when a
  release is cut, and you are credited there.
- With *Allow edits by maintainers* checked, small fixups (a doc line, a test
  name) can be pushed onto your branch instead of going back and forth.
- Draft PRs are welcome when you want feedback early.

## Changing the code

### The contract

The package has four parts: the Dart client (`lib/`), the native crash
handlers (`android/`, `ios/`, `src/`), the database
(`supabase/crashlytics.sql`) and the dashboard (`example/dashboard/`).
[docs/contract.md](docs/contract.md) is how they talk to each other: the
ingest batch and its items, the tables, what is stored on the device, the
method channel, the native report files and the fingerprint. A part that
disagrees with it is a bug in that part.

**To change how the parts talk, change docs/contract.md in the same pull
request as the code.** App versions already installed keep sending what the
contract said when they were built, so the database has to accept the old
form too; a change that cannot is a new `v`.

### Where things live

```
lib/
  supabase_crashlytics.dart   # The public API, exported from lib/src
  testing.dart                # FakeCrashlyticsBackend for apps' tests
  src/
    supabase_crashlytics.dart # SupabaseCrashlytics: initialize and crashes
    core/                     # Ids, sessions, the queue and its uploader,
                              # consent, device info, the method channel
    crash/                    # Dart errors, stack traces, fingerprints
    analytics/                # SupabaseAnalytics
    performance/              # SupabasePerformance
android/                      # The Kotlin plugin: JVM and ANR reports
ios/                          # The Swift plugin: NSException reports
src/                          # The C signal handler, shared by both
supabase/
  crashlytics.sql             # What apps run on their database
  test/                       # The SQL suite
test/                         # The Dart suite
  native/                     # The C suite
tool/
  test_sql.sh                 # Runs the SQL suite on Postgres 17 in Docker
  test_native.sh              # Builds and runs the C suite with clang
example/                      # An app that starts the package
  dashboard/                  # The web dashboard, deployed to GitHub Pages
docs/                         # The contract and the guides
```

### Tests

A bug fix gets a test that fails without the fix, and every limit of the
contract gets a test that it is enforced.

- **Dart**: `flutter test`. `test/core/` builds a `CrashlyticsCore` on a
  fake ingest function (`test/support/`) and drives its timers with
  `fake_async`; shared_preferences is stubbed with
  `SharedPreferences.setMockInitialValues`. CI fails below 95% line coverage
  of `lib/`.
- **SQL**: `tool/test_sql.sh` stubs the Supabase roles, installs
  `supabase/crashlytics.sql` twice and runs `supabase/test/*.sql`, once with
  the default grants of older projects and once without.
- **C**: `tool/test_native.sh` compiles `src/*.c` with each
  `test/native/*_test.c` and runs it three times: plain, with
  `-fsanitize=address,undefined`, and with `-DSBC_UNWIND_FP`, the
  frame-pointer walk arm64 uses. A test is a `main` that returns non-zero on
  failure; crash tests fork a child and check, with python3, the report it
  leaves.
- **Kotlin**: build the example once (`cd example && flutter build apk
  --debug`), then `cd example/android && ./gradlew
  :supabase_crashlytics:testDebugUnitTest`. Tests live in
  `android/src/test/kotlin`.
- **iOS**: `cd example && flutter build ios --debug --no-codesign` on macOS
  compiles the Swift and the C forwarder.
- **Dashboard**: `cd example/dashboard && flutter test`.

### Guidelines

- **Nothing recorded is lost to a failure.** An item is stored on the device
  before any network call, and a failed call keeps its items and backs off.
  Only a batch the database refuses for good (`22023`) is dropped.
- **Recording never throws into the app**, and the package never reports its
  own failures as crashes: an error in the reporter is printed in debug and
  dropped.
- **The signal handler only does async-signal-safe work**: no `malloc`, no
  `printf`, no locks (contract section 5.2).
- **Apps reach the data only through security definer functions.** Every
  table has RLS on and no policy, `anon` and `authenticated` have no table
  privileges, and the dashboard functions check `crashlytics_admins`. A new
  table or function keeps it that way, and the SQL suite checks it.
- `supabase/crashlytics.sql` must stay **re-runnable** (`if not exists`,
  `create or replace`): running it again changes nothing that is already
  right, and the SQL suite installs it twice to prove it.
- Each part keeps to its folder: `lib/src/core` for what every module
  shares, `lib/src/crash`, `lib/src/analytics` and `lib/src/performance` for
  one kind of data each.
- The runtime dependencies are `supabase`, `shared_preferences`, `http`,
  `package_info_plus` and `crypto`; a new one needs a good reason, since
  every app that installs the package pulls it in.
- All **public** members need `///` documentation comments, in **English**
  (pub.dev scores dartdoc coverage).
- Match the existing style; `analysis_options.yaml` is the source of truth.

### Commit messages

This project uses **Conventional Commits**, lowercase after the prefix
(`fix: keep the queue when the ingest call times out`): they keep the history
readable and make the next version bump obvious at a glance. Don't let it
block you; a title can be fixed before merge.

| Prefix | When to use | Version effect |
|---|---|---|
| `feat: ...` | New feature | minor bump |
| `fix: ...` | Bug fix | patch bump |
| `feat!: ...` | Breaking change | major bump |
| `docs: ...` | Documentation only | no bump |
| `test: ...` | Adding/fixing tests | no bump |
| `refactor: ...` | Refactor without behavior change | no bump |
| `chore: ...` / `ci: ...` | Maintenance, CI, tooling | no bump |

### What CI checks

Every PR runs these (`.github/workflows/ci.yaml`), and a PR is merged only when
they are green:

| Check | What it runs |
|---|---|
| `check` | format, `flutter analyze --fatal-infos` (package, example and dashboard), `flutter pub publish --dry-run` |
| `test (stable)` | the Dart suite on stable Flutter; fails below 95% line coverage of `lib/` |
| `test (beta)` | the same on the next Flutter |
| `min Flutter (3.35.0)` | analyze and the Dart suite on the oldest Flutter `pubspec.yaml` claims |
| `pana` | pub.dev's scorer; fails on any pub point below the maximum, but the 10 that a dependency of `supabase` loses for WASM |
| `dependency review` | fails if the PR adds a package or action with a known vulnerability |
| `sql` | `tool/test_sql.sh`: the SQL suite on Postgres 17 |
| `native-host` | `tool/test_native.sh`: the C suite, plain, with AddressSanitizer and with the frame-pointer unwinder |
| `android` | builds the example APK, which compiles the Kotlin and the C, and runs the Kotlin unit tests |
| `ios` | tests the Apple C on the macOS host, builds the example app without signing (Swift Package Manager), which compiles the Swift and the C, and runs the XCTests on a simulator |
| `ios (cocoapods)` | builds the example app with Swift Package Manager off, so the podspec path that apps on Flutter 3.35 to 3.43 use compiles too |
| `dashboard` | analyzes, tests and builds `example/dashboard` for the web |

Pushes to `main` also run `pages` (`.github/workflows/pages.yml`), which
deploys the dashboard to GitHub Pages (PRs only build it), and `scorecard`
(`.github/workflows/scorecard.yml`, also weekly): OpenSSF Scorecard grades
how the repository is run and files every gap under Security > Code scanning.

Actions in `.github/workflows/` are pinned to a full commit SHA with the version
as a trailing comment (`uses: owner/action@<sha> # vX.Y.Z`); Dependabot keeps
both up to date. A tag can be moved to point at other code; a SHA cannot.

## For maintainers

### Release process

1. In one commit, set `version:` in `pubspec.yaml` and make the top heading
   of `CHANGELOG.md` `## X.Y.Z`, crediting outside contributors.
2. Merge it, then push the tag:

   ```sh
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

   The `Release` workflow refuses a tag that is not on `main`, or that does
   not match `pubspec.yaml` and the top `## X.Y.Z` section of `CHANGELOG.md`.
   It then runs all of CI on the tagged commit, publishes to pub.dev
   (automated publishing through the `pub.dev` environment, no secret
   involved), and creates the GitHub Release from the changelog section plus
   GitHub's generated notes, grouped by PR label (`.github/release.yml`). A
   version with a `-` (`0.2.0-dev`) is marked as a prerelease. Label PRs as
   they merge and the notes sort themselves.
3. Do not run `flutter pub publish` by hand: the tag does it, and a version
   already on pub.dev makes the workflow fail. The one exception is the very
   first version, because pub.dev only enables automated publishing for a
   package that already exists.

### Dependency updates

Dependabot opens PRs monthly for the GitHub Actions, the pub dependencies
(package, example and dashboard) and the Kotlin side's Gradle dependencies,
each ecosystem grouped. Updates wait seven days after a release, so a
hijacked one is usually pulled before it reaches a PR; security fixes come
right away. They go through the same checks as anything else.

## License

By contributing, you agree that your contributions will be licensed under the
project's [MIT License](LICENSE).
