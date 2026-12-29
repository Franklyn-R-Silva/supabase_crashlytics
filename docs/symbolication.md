# Symbolication

A release build can hide its stack traces: `--obfuscate` renames Dart code,
R8 renames Java and Kotlin, and the shipped `.so` files and iOS binaries carry
no debug information. The crashes still arrive and are grouped, but their
frames read as offsets and short names. The symbolize command turns them back
into readable traces with the debug files of the build, then regroups each
crash under the fingerprint its readable frames give, so it lands in the same
issue as the same crash from a build that was never obfuscated. A crash that
lands in a closed issue and happened at or after it was closed makes it
`regressed`, as a new crash would.

```sh
SUPABASE_SERVICE_ROLE_KEY=sb_secret_... \
dart run supabase_crashlytics:symbolize --url https://<ref>.supabase.co \
  --debug-info build/symbols \
  --mapping build/app/outputs/mapping/release/mapping.txt \
  --app-version 1.4.0 --app-build 37 \
  --native-libs build/app/intermediates/merged_native_libs/release/mergeReleaseNativeLibs/out/lib
```

Run it from the root of the app: the `name` in its `pubspec.yaml` is the
package whose frames count as the app's own, as the client counts them. It
runs on a developer machine or in CI, never in the app. It needs the
service role key (the secret key, `sb_secret_...`, under Project Settings >
API Keys), which it reads from `SUPABASE_SERVICE_ROLE_KEY` only: there is no
flag for it, so it stays out of shell history and CI logs.

## What each kind needs

| Crash | Option | File from the build | Tool |
|---|---|---|---|
| Obfuscated Dart (`dart`, `flutter`) | `--debug-info <dir>` | the `--split-debug-info` directory (`app.android-arm64.symbols`, `app.ios-arm64.symbols`, …) | `flutter symbolize` |
| Java and Kotlin shrunk by R8 (`jvm`, `anr`) | `--mapping <file>` with `--app-version` and `--app-build` | `mapping.txt` | `retrace` |
| Android native (`signal`) | `--native-libs <dir>` | the unstripped `.so` files | `llvm-symbolizer` |
| iOS native (`signal`, `nsexception`) | `--dsym <dir>` | the `.dSYM` bundles | `atos` (macOS only) |

Pass the options for the files you have; a crash whose option is missing is
skipped and listed, not failed.

## Build flags and the files to keep

Keep the files of every build you ship: a crash can only be symbolicated with
the files of the very build it came from, and `flutter clean` deletes them.

### Android

```sh
flutter build apk --release --obfuscate --split-debug-info=build/symbols
# or: flutter build appbundle --release --obfuscate --split-debug-info=build/symbols
```

- `build/symbols/`: one `app.android-<arch>.symbols` file per architecture,
  for `--debug-info`.
- `build/app/outputs/mapping/release/mapping.txt`: the R8 mapping, for
  `--mapping`. R8 is on for Flutter release builds unless the app turned
  `isMinifyEnabled` off.
- The unstripped `.so` files, for `--native-libs`:
  `build/app/intermediates/merged_native_libs/release/mergeReleaseNativeLibs/out/lib/`
  (one directory per ABI; with a flavor, `<flavor>Release` in both places).
  Or unzip `build/app/outputs/native-debug-symbols/release/native-debug-symbols.zip`
  and pass that directory: its `<abi>/libfoo.so.sym` files (symbol names) are
  read too, and so are the `.so.dbg` files (file and line) that
  `android.buildTypes.release.ndk.debugSymbolLevel = "FULL"` in
  `android/app/build.gradle.kts` produces.

### iOS

```sh
flutter build ipa --release --obfuscate --split-debug-info=build/symbols
```

- `build/symbols/`: `app.ios-arm64.symbols`, for `--debug-info`.
- `build/ios/archive/Runner.xcarchive/dSYMs/`: the `.dSYM` bundles of the app
  and its frameworks, for `--dsym`. An archive made in Xcode keeps them in
  `~/Library/Developer/Xcode/Archives/<date>/<name>.xcarchive/dSYMs/`. Release
  builds write them with the default Debug Information Format, "DWARF with
  dSYM File".

## How files are matched

- `.symbols` files and `.so` files by their GNU build ID, dSYMs by their UUID,
  so a directory may hold the files of many builds and architectures. The
  crash's build ID is the one in the header of an obfuscated Dart trace, or
  the one of the module of its first in-app native frame.
- Native frames of the app's other modules are matched by file name: on
  Android the file of that name next to the matched one (the same build and
  ABI), on iOS the dSYM of that name with the same architecture. A native
  crash with no build ID at all is matched by file name only, in the ABI
  directory the device loaded the library from.
- A crash whose build ID no file has is skipped: those files are of another
  build.
- `mapping.txt` carries no ID that a crash has, so it is tied to a build by
  `--app-version` and `--app-build` (the version name and number of the build
  it came from, `1.4.0` and `37` for `version: 1.4.0+37`): it is applied only
  to JVM crashes and ANRs of that build, and the others are skipped.

A JVM crash is grouped by its root cause (the innermost `Caused by:`), and an
ANR by the main thread of its thread dump, as the Android handler reports
them; the retraced class of the root cause replaces the stored exception type.

Native frames are looked up as the tools expect them:

- Frames after the first of a native crash, and all frames of an NSException,
  are return addresses: the command looks up the instruction before each one,
  the call, so file and line point at the calling line.
- On Android the offset counts from the library's first loaded segment, so the
  vaddr of that segment (0 in the libraries the NDK builds) is added.
- On arm64 the unwinder reports the link register as the second frame, which
  points back into the crashing function once it has called anything: when
  the first two frames resolve to the same function, the second is dropped.

## Tools

| Tool | Where it is looked for | If missing |
|---|---|---|
| `flutter` | `PATH` | install Flutter and put its `bin` on `PATH` |
| `retrace` | `cmdline-tools/latest/bin` (else the newest `cmdline-tools/<version>`) under `ANDROID_HOME` or `ANDROID_SDK_ROOT` | `sdkmanager "cmdline-tools;latest"` |
| `llvm-symbolizer` | the NDK at `ANDROID_NDK_HOME`, else the newest `ANDROID_HOME/ndk/<version>` | `sdkmanager "ndk;<version>"` |
| `atos` | `PATH`, on macOS only | install Xcode; run iOS native crashes on a Mac |

A missing tool never stops the run: the crashes that need it are skipped with
a line that names the tool and the variable to set.

## Options

| Option | |
|---|---|
| `--url <url>` | The project URL. Required. |
| `--debug-info`, `--mapping`, `--native-libs`, `--dsym` | The files of the build, as above. At least one. |
| `--app-version <name>`, `--app-build <number>` | The build `--mapping` belongs to. Required with it. |
| `--in-app-package <package>` | The app's own packages besides the one its `pubspec.yaml` names, when it sets `inAppPackages`; repeat it for several. Pass the same as the app does, or crashes group differently after symbolication. |
| `--build-id <id>` | Only the crashes of this build. |
| `--limit <n>` | At most this many crashes (default: all, read 100 at a time). |
| `--dry-run` | Run the tools and print what would change, write nothing. |

## Output

One line per crash, `symbolicated`, `skipped: <reason>` or `failed: <reason>`,
with the new fingerprint, title and subtitle of each symbolicated crash (and,
with `--dry-run`, the top of its readable trace). It ends with the counts and
the skip reasons:

```text
3 symbolicated, 2 skipped, 0 failed.
  skipped 2: native frames: pass --native-libs
```

The exit code is 64 for a usage error (an unknown option, no key, a path that
does not exist), 1 when the database could not be read, and 0 otherwise, even
when some crashes were skipped or failed. A symbolicated crash is not read
again; skipped and failed ones are, on the next run.

## In CI

Symbolicate in the job that builds the release, and keep the files for the
crashes that arrive later: those of this build come in after users get it.

```yaml
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
      - uses: subosito/flutter-action@v2
        with:
          channel: stable
      - run: flutter build appbundle --release --obfuscate --split-debug-info=build/symbols
      # Every file the command can use, kept with the release.
      - run: |
          mkdir -p debug/native-libs
          cp -r build/symbols debug/symbols
          cp build/app/outputs/mapping/release/mapping.txt debug/mapping.txt
          cp -r build/app/intermediates/merged_native_libs/release/mergeReleaseNativeLibs/out/lib/. debug/native-libs/
      - uses: actions/upload-artifact@v7
        with:
          name: debug-files-${{ github.ref_name }}
          path: debug/
          retention-days: 90
      # GitHub's Ubuntu runners have the Android SDK (retrace) and an NDK
      # (llvm-symbolizer), with ANDROID_HOME and ANDROID_NDK_HOME set.
      # From the app root, whose pubspec.yaml names the app's package and has
      # the version the mapping belongs to.
      - run: >-
          dart run supabase_crashlytics:symbolize --url "$SUPABASE_URL"
          --debug-info debug/symbols --native-libs debug/native-libs
          --mapping debug/mapping.txt
          --app-version "$(sed -n 's/^version: *\([^+]*\)+.*/\1/p' pubspec.yaml)"
          --app-build "$(sed -n 's/^version: *[^+]*+\([0-9]*\).*/\1/p' pubspec.yaml)"
        env:
          SUPABASE_URL: ${{ vars.SUPABASE_URL }}
          SUPABASE_SERVICE_ROLE_KEY: ${{ secrets.SUPABASE_SERVICE_ROLE_KEY }}
```

Run the last step again later, for example from a scheduled workflow that
downloads the artifact of the release in production
(`actions/download-artifact` with its `run-id`), so the crashes of that build
get symbolicated as they arrive. For iOS native crashes run it on a
`macos-latest` runner, where `atos` is, with `--dsym
build/ios/archive/Runner.xcarchive/dSYMs`.

Keep the service role key in a secret and pass it through `env:` as above;
never put it in `run:` or in a file in the repository.
