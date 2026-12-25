---
paths:
  - "Sources/PlaybackRender/Feeder.swift"
  - "Sources/PlaybackRender/PumpTimer.swift"
  - "Sources/PlaybackRender/SampleBufferAudioOutput.swift"
  - "Tests/PlaybackRenderTests/**"
---

# Render tests on the real output

- `SampleBufferAudioOutputIntegrationTests` and `SampleBufferAudioOutputAutoFlushTests` play through the Mac's default
  output in wall time. The position rate, the order of events and the end frame are always checked: they hold under load.
- How late `.ended` arrives is checked only loosely, or not at all: macOS coalesces the pump timer, a synchronizer rate
  change blocks, and a loaded machine adds seconds.
- After a change to the feeder, the pump or the output, run the tight bounds on an idle Mac:
  `RENDER_EVENT_BOUNDS=1 swift test --filter 'SampleBufferAudioOutput(Integration|AutoFlush)Tests'`.
