# Progress

Running log of meaningful changes. Newest first.

---

## 2026-12-11 — Explicit frequency retuning

Replaced the debounced auto-retune with explicit actions: Enter in the frequency field starts playback or retunes a running session, stepper clicks retune immediately, and the field value snaps to the FM grid on submit, blur, and playback start. The band range and grid-snapping now live in `TunerState` (`frequencyRangeMHz` / `snappedFrequencyMHz`).

## 2026-12-10 — CI: switch to Xcode 27 runner

Switched `build.yml` from `macos-26` (Xcode 26.6) to the GA `xcode-27` runner with Xcode 27.2 selected, matching local; the 26.x SDK lacks Sendable annotations for `AVAudioEngine`/`AVAudioPlayerNode` and broke `AudioPlayer`.

## 2026-11-13 — Tidy CLI scan output

Added `scan --quiet` to omit frequencies without HD Radio. Found stations now use `93.9 MHz (PMSI 1)` and shorter `Audio:` / `Data:` labels; empty station-name lines are no longer printed.

## 2026-11-07 — Stream sample files with FileHandle

Replaced the leftover `fopen`/`fread`/`fclose` feeder in `TunerSession` with a lazy `FileHandle.read(upToCount:)` chunk stream; pacing at the CU8 byte rate is unchanged. Tests now stream the bundled sample instead of loading it whole.

## 2026-11-06 — Exit CLI after paced audio drains

`listen-file` now waits for AVAudioPlayerNode playback-completion callbacks after input EOF before stopping and exiting.

## 2026-11-06 — Removed the file-backed NRSC5 input path

Both GUI and CLI sample playback now use the paced `nrsc5_open_pipe` path; removed the unused `.sampleFile` / `nrsc5_open_file` bridge.

## 2026-11-06 — Added CLI playback for NRSC5 sample files

Added `tunedtwo-cli listen-file <file>` with `nrsc5_open_pipe`, feeding uncompressed CU8 samples at the capture rate so metadata tracks playback. Both listen commands share metadata/failure handling and accept optional `--subprogram` (default 0); metadata output is ISO-8601 timestamped.

## 2026-11-05 — Switched `libnrsc5` from dylib to static `libnrsc5.a`

`scripts/build-nrsc5.sh` now merges `libnrsc5_static.a` with the static archives for `faad2`, `fftw`, `rtlsdr`, and `libusb` into `Vendor/nrsc5/build/static/libnrsc5.a`. `Package.swift` links the static archive via `-L Vendor/nrsc5/build/static` and the build-tree rpath was removed. `build.sh` and the `Makefile` no longer copy `libnrsc5.dylib` into the app bundle or CLI output. CMake/Homebrew tools are still required at build time, but the dylib/rpath complexity is gone.

## 2026-11-05 — Fixed static-link runtime crash in libusb

`scripts/build-nrsc5.sh` now exports `MACOSX_DEPLOYMENT_TARGET=26.0` and `ac_cv_func_pipe2=no`. The latter prevents libusb's `configure` from detecting the macOS SDK's weak `pipe2` stub, which resolves to `NULL` at runtime on macOS 26 and caused `tunedtwo-cli listen` / GUI Play to segfault. With `pipe2` disabled, libusb falls back to `pipe()` + `fcntl(FD_CLOEXEC)`. Verified that `tunedtwo-cli listen` now initializes the RTL-SDR tuner without crashing.

## 2026-11-05 — Cleaned up `CNrsc5` SwiftPM wrapper

Removed the `Sources/CNrsc5/shim.h` indirection and pointed `module.modulemap` directly at `Vendor/nrsc5/include/nrsc5.h`. Dropped the redundant `.linkedLibrary("nrsc5")` from `Package.swift` since the module map already carries `link "nrsc5"`. Kept `CNrsc5` as a separate `systemLibrary` target and kept the per-target `-L` `unsafeFlags` (the rpath flags were removed shortly after when the build switched to a static library). This is the first baby step toward [`plans/nrsc5-native-build.md`](plans/nrsc5-native-build.md); a build-tool plugin was explicitly deferred.

## 2026-11-05 — Fixed `make release` for SwiftPM 6.4

`build.sh` no longer passes multiple `--product` flags to `swift build`; Swift 6.4 only honors the last one, so release builds were emitting only `tunedtwo-cli` and missing `TunedTwo`. Changed to separate `swift build --product TunedTwo` and `swift build --product tunedtwo-cli` invocations so both products are produced reliably across Swift 6.2+ and both native/swiftbuild build systems.

## 2026-11-05 — Removed source selector, sample file via env var

Removed the Source dropdown from the UI. Sample-file playback is now
triggered by `TUNEDTWO_SAMPLE_FILE`; when set, the app auto-starts and the
frequency line shows the file name. `TUNEDTWO_SMOKE_TEST` still controls the
self-terminating smoke-test report. The app bundle no longer includes
`sample.bin`; tests and the smoke-test script use the extracted
`Resources/sample.bin` directly.

## 2026-11-04 — HERE traffic and weather map tests

Added HERE ingest tests for `TrafficMap` and `WeatherMap`, plus per-tile
bounding-box reference data in `TrafficMapTests`.

## 2026-11-04 — CLI traffic-map handles HERE tiles

`traffic-map` now ingests dumped HERE tiles (`*_trafficMap_*.png`) and only
parses `TMI_*.txt` config files. Added `TrafficMap.parseHereTrafficName` and
`processHereImageFile(info:data:)`.

## 2026-11-04 — Added tuner coverage tests

Added headless smoke tests for `nameForDSDMIMEType`, `TunerSession`
init/teardown, and `Nrsc5Context` decoding the bundled `sample.bin`.
Fixed `SampleFileProvider`'s dev fallback for SwiftPM tests.

## 2026-11-04 — Raised minimum target to macOS 26

Bumped the deployment target and toolchain floor to match the host SDK and modern control behaviors.

## 2026-11-03 — Migrated to SwiftPM-first build

Replaced the XcodeGen-generated `.xcodeproj` with a root-level `Package.swift` and a `Makefile`/`build.sh` workflow modeled on [tqbf/swiftui-app](https://github.com/tqbf/swiftui-app).

The `libnrsc5` CMake build remains a Makefile pre-step. Making it native to SwiftPM is the next major follow-on.
