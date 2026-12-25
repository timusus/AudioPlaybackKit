# CLAUDE.md

**AudioPlaybackKit** (`timusus/AudioPlaybackKit`, public, MIT) is the iOS and macOS playback engine behind **Shuttle
Podcasts** (`timusus/shuttle-podcasts`) and **Shuttle2** (`timusus/shuttle2`): decode, network byte source, render,
player and Now Playing, with test-support products of fakes. `Package.swift` lists every product and what it is for.

What stays in the apps: podcasts, ads, shuffle, the sleep timer, persistence, UI, and effects (skip-silence, Voice
Boost), which an app passes in as `AudioProcessor`s. Auth headers reach the byte source already resolved.

Each layer uses only the public API of the one below. How they work is in `docs/architecture.md`; why is in
`docs/decisions/` (index in its `README.md`; the render layer is ADR-0018, the player ADR-0019). Read the ADR for an
area before changing its behaviour.

## Commands

```sh
swift test --filter <Class>                         # iterate on the tests you touch
scripts/test-fast                                   # once before you finish: all but conformance, parallel, about 90 s
swift test --filter PlaybackDecodeConformance       # several minutes; only when decode or demux code changes
GOLDEN_UPDATE=1 swift test --filter PlaybackDecodeConformance   # after an intended change; review the JSON diff
scripts/test-all                                    # the whole suite: releases and FFmpeg rebuilds only
xcodebuild test -scheme AudioPlaybackKit-Package -only-testing:PlaybackStreamingTests \
  -destination "$(sim destination)" -parallel-testing-enabled NO -collect-test-diagnostics never   # an exclusively held pool simulator
```

- `scripts/test-fast` writes `.build/test-fast.log` and prints a verdict. Read the log; never pipe test output through
  `tail` or `head`. swift-testing's "Test run with 0 tests" is not the XCTest result.
- `land` and PR CI run what `test-fast` runs, and add conformance only when the change touches decode, FFmpeg,
  `Package.swift` or the conformance tests. CI also runs `PlaybackStreamingTests` on an iOS simulator.
- `Tests/PlaybackDeviceTests` is outside `swift test`: `land` compiles it and `scripts/device-test.sh` runs it.
- What each suite covers, conformance, rebuilding FFmpeg and releasing: `docs/contributing.md`.

## FFmpeg

- LGPL-2.1 only, shipped as a dynamic framework each closed-source app embeds so users can relink (ADR-0001). Never
  link it statically or enable mergeable libraries, and never add `--enable-gpl`, `--enable-version3`,
  `--enable-nonfree` or an external library beyond the system zlib.
- One music-superset build serves both apps (ADR-0006), and an app links exactly one FFmpeg. The format lists are at
  the top of `scripts/build-ffmpeg.sh`; a new format needs a conformance fixture.
- `Frameworks/FFmpeg.xcframework` is committed as plain git objects, because SwiftPM does not run Git LFS and CI
  publishes no release assets. `scripts/build-ffmpeg.sh` generates it and the headers in `Sources/CFFmpeg/include`: it
  takes several minutes, so run it in the foreground, and commit the result alone as `build: rebuild ffmpeg ...`.

## Conventions

- Time, the network, the file system and the OS sit behind a seam a test can drive. A behaviour without a
  deterministic test is not done.
- When in doubt follow androidx/media (media3): its `DataSource`, `Extractor` and `DefaultHttpDataSource` code and
  issues are the reference for edge cases. Cite the class or issue in the ADR or commit, and say why when deviating.
- Public API is the contract with two apps: `public` only when an app needs it, `Sendable`-friendly.
- Consumers pin a tag, never a branch. A public API change is a minor bump at 0.x; so is any decoder change that
  alters PCM, and the release note says what moved.
- Conventional commits (`feat:`, `fix:`, `refactor:`, `build:`, `docs:`, `test:`).
- `.swiftformat` is the style and `land` lints the whole tree. Fix a finding with `swiftformat <files>`. Once per clone:
  `git config core.hooksPath scripts/git` and `git config blame.ignoreRevsFile .git-blame-ignore-revs`.

## Code health

- `codehealth here <files>` prints what a file already carries: open findings, dependents and layer.
- `land` drops a branch that adds a blocking finding, so run `codehealth gate --base origin/main` before you finish.
  Exit 1 is a new finding from your change; exit 2 is the tool failing.
- If a finding is wrong for its site, put `// codehealth-ignore <rule>: <why this site is accepted>` on the line or the
  one above; the reason is required. Never split or reshape code only to silence a rule.
