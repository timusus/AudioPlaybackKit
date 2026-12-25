---
paths:
  - "Sources/CStreamDecode/**"
  - "Sources/PlaybackDecode/**"
  - "Tests/PlaybackDecodeConformanceTests/**"
---

# Decoder and seek modules

- Use only FFmpeg's public libav* API. Patch FFmpeg (`scripts/ffmpeg-patches/`) only for a bug the pinned tag has and
  the C here cannot work around.
- Seeks are sample-accurate: the demuxer is put a pre-roll before the target, and the decoder
  decodes and drops up to it. FLAC has no pre-roll (its seek finds a frame by its headers).
- `seek.c` owns the read budget and the fallback ladder. Each format's rules are one `seek_<format>.c` module, picked by
  `sd_seek_format_for`; `seek_generic.c` serves the rest (MP4 other than AAC, WAV, AIFF, Matroska). Add a module there
  rather than special-casing in `stream_decode.c` (ADR-0012).
- A VBR MP3 seek further from a frame of known time than one seek's byte budget lands by Xing TOC or
  bitrate estimate and is the one inexact landing; with no Xing frame, frames already read count as
  known (`mp3_index_anchor`).
- Any decoder change shows as a golden diff: run the conformance suite
  (`swift test --filter PlaybackDecodeConformance`) and review it.
- A bug found and not fixed is pinned under `XCTExpectFailure` with its issue, not left red: a fixture's finding in
  `KnownIssues.swift` or `KnownIssues+Codecs.swift`, any other at its test. A pin can outlive its issue, since some are
  closed as not planned; remove it only when the bug is fixed.
