# Sensor replay in a test app

Add the [MacPilotSensorReplay dynamic library](../sensor-replay/Package.swift) to the test host or a dedicated Debug app target with **Embed & Sign**; confirm `Frameworks/MacPilotSensorReplay.framework` in the built app (a simulator can resolve it from a build directory even if the installed app lacks it; a device needs it embedded). iOS 16+, watchOS 9+, devices and simulators (playback verified on a physical iPad and an iPhone simulator; watchOS only SDK-typechecked, not on a physical Watch). Keep it out of the shipping target. Connect the handler to the consumers that normally receive sensor data; stop live sources during replay; keep workout consumers in test mode when a real workout would start a HealthKit session or write a sample.

```swift
import MacPilotSensorReplay

let playback = Task { @MainActor in   // retain: ending the test cancels it
    let (id, replay) = try await SensorReplay.receiveNext()
    try await replay.play { event in
        switch event.input {
        case .microphone(let sample): try audioConsumer(sample.buffer())
        case .camera(let frame): try imageConsumer(frame.image())
        case .motion(let sample): motionConsumer(sample)
        case .location(let fix): locationConsumer(fix.location(at: Date()))
        case .workout(let sample): workoutConsumer(sample)
        }
    }
    reportCompletion(id)
}
```

Replace the consumers and `reportCompletion` with the app's own. AVFoundation capture, previews, permission prompts and HealthKit access stay the app's concern; system services and other apps keep real sources.

## Deliver a fixture
1. Install the instrumented app. Simulator: explicit UDID of a booted simulator that is free or claimed by your session (`sensor_replay` refuses ones claimed by another session; free ones get an automatic use record). Physical iPhone/iPad/Watch: CoreDevice UUID from `device list`, and `device allow` on the same connection while unlocked.
2. `sensor_replay` with `platform` (`simulator`|`device`), `device`, `app` (bundle ID), `fixture` (absolute JSON path). [Sample](../sensor-replay/Fixtures/running.json) covers all five inputs.
3. The tool validates the whole timeline, writes a UUID-named file in the app's Documents, compares stored bytes, publishes a ready marker; `staged` holds the UUID. Confirm playback from the app's values or completion UUID.

`receiveNext()` claims one ready fixture, reads it, and deletes the UUID JSON and its `.ready`/`.claim` markers (`SensorReplay.remove(id:)`) whether decoding succeeds or fails (devicectl cannot delete files on physical devices). Cancel the task to stop waiting. Cancelled/failed playback may have delivered a prefix; keep the decoded `SensorReplay` to inspect or replay. Apps reading a known UUID without `receiveNext()` use `SensorReplay.load(id:)`/`remove(id:)`. Call `receiveNext()` again per fixture; stage one timeline at a time when order matters.

Cadence test: [2.8 steps/s fixture](../sensor-replay/Fixtures/cadence-2.8.json) sends cumulative steps (+168 between 10 and 70 s = 168 steps/min). In a Runner's Heart test target forward each `motion.steps` to `RunSimulatedStepSource` with `source.send(Double(event.offsetMs) / 1000, steps)`.

## Format (version 1)
`version: 1`, `events` array, one payload per event. `offsetMs` = ms since playback start, nondecreasing; equal offsets keep array order; absolute monotonic deadline per event.

| Payload | Fields and units |
|---|---|
| `microphone` | `sampleRate` Hz 8000–192000; `pcmS16LE` base64 mono s16 little-endian, one chunk per delivery. |
| `camera` | `imageData` one base64 PNG/JPEG, ≤8192 px per side and 16,777,216 px total. |
| `motion` | `accelerationG`, `rotationRate` ({x,y,z}; g, rad/s); `steps` cumulative nonnegative. |
| `location` | `latitude`,`longitude` deg; optional `altitudeMeters`, `horizontalAccuracyMeters`≥0, `verticalAccuracyMeters`≥0 (default `0` with altitude, else `-1`), `speedMPS`≥0, `courseDegrees` 0…<360. |
| `workout` | Any of `heartRateBPM`, `distanceMeters`, `activeEnergyKcal` (totals), `cadenceSPM`, `phase` (`running`,`paused`,`ended`). |

Limits: 1–100,000 events over 24 h, ≤16 MiB JSON incl. media. Meant for short media and sparse workout timelines. Playback follows the app's scheduling and suspension.
