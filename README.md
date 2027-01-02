# Garnet Audio

An owner-driven stereo mixer, optional default-device output and microphone
capture. [Kino Device](https://github.com/kino-player/kino-device) provides
the native miniaudio bridge. Use the mixer alone for headless and offline work.

Each `Garnet::Audio::Mixer` is a `Kino::Audio::Session`.
[Kino Mixer](https://github.com/kino-player/kino-mixer) owns the stereo
render loop, routing, clocks, modulation, voice limits, snapshots, bank
patterns, adaptive music, multi-listener placement and acoustic transitions.
[Kino](https://github.com/kino-player/kino)
connects the session to file, byte and IO decoders. Garnet supplies content
sources, engine errors, deferred release on the owner thread, cue attribution and
game integration. Existing handles belong to the mixer that created them.
The stereo master hard clips once at output.

The optional `kino/melody_bay` bridge renders patches and file-backed clip
nodes. Garnet loads it automatically. Kino closes finished streams and
reports completions. If a procedural `SoundSource` temporarily runs dry,
return zero frames with `finished?` false. The
mixer retries on the next block and preserves fractional pitch across short
reads. Set `finished?` when the last frames have been delivered so the mixer
can close the source at the correct sample.

`shards install` builds the bridge automatically. If you skipped postinstall
scripts, run this from the project that installed the shards.

```sh
cmake -P lib/kino-device/native/build.cmake
```

On Windows, use CMake and the Visual Studio 2022 C++ workload for MSVC.
The archive is `lib/kino-device/native/build/kino-device.lib`.
miniaudio loads WASAPI and its other backends at run time, so nothing else
needs installing. Without an output device, `Device.new` raises and
`Plugin.new(device: true)` falls back to its headless mixer.

Create an immutable `Sound` from normalized interleaved Float32 samples,
decode a short memory-backed WAV, AIFF, CAF, FLAC, MP3, Ogg Vorbis, Opus,
AAC, or M4A (AAC/ALAC) stream via `Sound.decode(bytes)`, or
read one from a `Garnet::Content::Source` with `Sound.load(source)`.
`Sound#samples` is a read-only view of its interleaved stereo samples. Requiring
the shard registers a default `"sound"` importer for `.wav`, `.aiff`, `.aif`,
`.caf`, `.flac`, `.mp3`, `.ogg`, `.opus`, `.aac`, and `.m4a`
(see [content](../content/README.md#default-importers)). It validates the
audio in blocks and preserves the original encoded file for streaming.
`Sound.load` still defaults to a maximum of 2,880,000 decoded frames
(60 seconds at 48 kHz). Use `play_stream` for longer recordings. A `Mixer`
plays sounds on nested gain buses and supports stop, seek, pitch, pan, loop
points and sample-clock scheduling. Loop bounds are zero-based source frame
indices with an exclusive end. `render` advances the output sample clock and
`drain_events` returns finished or stopped voices with their frame numbers.
Drain completions regularly to free voice capacity.

A `Device` opens on its owner thread. Pump PCM from the mixer before starting
and regularly during playback. The native callback reads a preallocated
single-producer ring and fills underruns with silence. Read consumption and
underrun counters with `stats`. `stop` suspends consumption and `start` resumes
with the queued PCM. Call `close` before disposing of the owner. Voice
completion refers to rendered frames. The device may still have queued audio.

```crystal
mixer = Garnet::Audio::Mixer.new
mixer.play(sound)
device = Garnet::Audio::Device.new
begin
  device.pump(mixer)
  device.start
  # Call device.pump(mixer) from the application's frame loop.
ensure
  device.close
end
```

To record a single bus while hearing the full mix, attach a tap on the mixer
owner thread. Each callback receives read-only interleaved stereo samples and
the absolute mixer frame of the first sample. Copy what you need into a
bounded buffer before returning. The mixer reuses the slice and can deliver
several segments in one render, including silence. Keep callbacks short.
Do not perform I/O, raise exceptions or modify the mixer inside them.

```crystal
tap = mixer.tap_bus(music) do |samples, first_frame|
  # Copy samples into your recording buffer here.
end
# Render or pump as usual, then detach on the owner thread.
mixer.remove_tap(tap)
```

Both positions include inserts and sidechain ducking. The default captures
the bus after its own fader, before parent processing and master clipping.
Use `pre_fader: true` to ignore the bus's gain automation. Multiple taps can
observe the same bus independently. Closing the mixer removes them all.

Use `Mixer#play_stream(path, bus: music, loop: true)` for long WAV, AIFF, CAF,
FLAC, MP3, Ogg Vorbis, Opus, AAC, or M4A files, or pass a `Garnet::Content::Source` instead of a path. A
`FileSource` is checked against its revision and then streamed from its path;
other sources are read into memory once when the voice starts and decoded
incrementally from that copy. Stream voices share the mixer's bus, pan, gain and output clock.
`buffer_frames` bounds each voice's decoded buffer. `seek` uses frames at the
mixer sample rate. Both `Mixer#play_stream` and `Output#stream` accept
`region: Garnet::Audio::StreamRegion.new(48_000, 96_000)` to play from
1 s to 2 s at 48 kHz. The start is inclusive and the end exclusive. With
`loop: true` playback returns to the region start or, without a region, to
the file start. Seeks are absolute and must stay inside the region. Seeking
and looping require a seekable source. Codec seek precision can vary.
Streams support occlusion and pitch automation. Pass `pitch: 0.5` for
half-speed playback or `pitch: 2.0` for double speed. Pitch and playback
speed change together. Retune a running stream with `output.pitch(cue, ratio)`
or use `mixer.pitch`, `mixer.set_pitch` and `mixer.bind_voice_pitch` on its
owner thread. Linear interpolation crosses decoder buffers and wraps to the
region start when looping. Seeks discard fractional position and buffered
samples. A stream read error emits a `Failed`
completion. Call `mixer.close` on its owner thread to release active decoders.

The optional scene binding supplies listener-relative gain and pan. Platform
device-change orchestration remains open. [Scene binding](../audio-scene)

### Positional audio without a scene

Garnet forwards world vectors to Kino Mixer for both direct and queued
playback. Positions retain their double precision when saved in acoustic maps.

Create a `SpatialMixer` over a `Mixer`, set its `listeners`, and play sounds
with a world-space `Position` and audible range. Each listener supplies a
normalized right axis. `Listener.from_yaw` is a convenience for Z-up scenes.
With several listeners, the strongest attenuation determines level and stereo
direction is weighted by each listener's audibility. A `SpatialCue` can
schedule a delay in seconds or as a `Time::Span`. Use `SpatialMixer#place` to update a moving
voice, or call `Mixer#play` directly for music, UI, and custom DSP control.

Everything that takes a `Position` also takes a `Garnet::Math::Vec3`
(`Position#to_vec3` converts back), and ranges accept any `Number`. Gain, pan
and pitch arguments on `Mixer`, `Output` and `SpatialMixer` accept any
`Number` too, so `mixer.play(sound, gain: 0.5)` needs no `_f32`.

The mixer runs on its creating thread. `Device#pump` fills an output buffer
on that thread and the native audio callback consumes it independently.
`Mixer#render` writes to a caller-provided buffer for offline or custom output.

## Devices and microphone capture

`Audio.capture_devices` and `Audio.playback_devices` list devices without
opening them. Each `DeviceInfo` has a `name`, an opaque `id`, a `default?`
flag and its native `formats` (`DeviceFormat`: sample format, channels and
rate, where zero means "any"). Ids belong to the backend that listed them and
can change across plug events, so persist the name and look it up again.

`Capture.new` opens the default input (or `Capture.new(info.id)`) on its owner
thread. It delivers interleaved Float32 at the requested `sample_rate` and
`channels` (48 kHz mono by default; pass `nil` for the device's native
values) and reports the device's own `device_format`, `device_channels` and
`device_sample_rate`. The realtime callback writes into a preallocated
lock-free ring of `capacity` frames and updates atomic meters; it never
allocates or locks. The owner pulls:

```crystal
capture = Garnet::Audio::Capture.new
recording = Garnet::Audio::Recording.new(capture)
begin
  capture.start
  # Every frame on the owner thread:
  recording.pull(capture)          # or capture.read(buffer) for raw frames
  level = capture.meter            # peak/RMS (linear and dBFS) since the last call
  dropped = capture.stats.overrun_frames
ensure
  capture.stop
  capture.close
end
recording.write_wav("take.wav")    # 16-bit PCM; bits: 32 writes float
sound = recording.to_sound         # stereo Sound for a Mixer
```

Read at least once per `capacity` frames: input that does not fit is dropped
and counted in `stats.overrun_frames` (it is still metered). `stop` keeps the
ring's frames; `start` resumes. `Recording` stops at `max_frames` (ten
minutes by default) and leaves the rest in the ring.

`Capture.headless(sample_rate:, channels:, capacity:)` has no device;
`#inject(samples)` feeds the same native producer path the callback uses, for
deterministic specs and offline analysis. `Backend::Null` selects miniaudio's
virtual device, which needs no hardware and captures silence in real time.
`Backend::System`, the default for everything, never falls back to it.

Platform notes:

- **macOS and iOS** ask the user for microphone access the first time a
  capture device opens, and `Capture.new` blocks inside Core Audio until the
  prompt is answered. App bundles must declare `NSMicrophoneUsageDescription`
  in `Info.plist` or the process is denied (or killed, on iOS). A binary run
  from a terminal inherits the terminal's permission. Listing devices needs
  no permission. On iOS miniaudio sets the `PlayAndRecord` session category.
- **Android** needs the `RECORD_AUDIO` permission in the manifest and granted
  at run time.
- **Windows** captures through WASAPI and **Linux** through PulseAudio, ALSA
  or JACK, all loaded at run time; nothing else needs installing.
- Without an input device or permission, `Capture.new` raises `Audio::Error`.

## Audio plugin

`require "garnet-audio/plugin"` adds engine-managed audio to a `Garnet::World`:

```crystal
world.add_plugin(Garnet::Audio::Plugin.new)

world.schedule.add(:update, name: "sfx") do |w, _|
  output = w.resource(Garnet::Audio::Output)
  cue = output.play(chime, :effects, gain: 0.8_f32)
  w.events(Garnet::Audio::CueFinished) { |done| }   # finished, stopped or failed
end
```

`Output` queues commands (`play`, `stream`, `stop`, `gain`, `pan`, `pitch`,
`volume(channel, gain)` and `send { |engine| }` for anything else) and returns
a `Cue` immediately. Cues play on `Channel` buses (master, music, effects,
ambience, dialogue). `play` takes a `delay:` in seconds or as a `Time::Span`.

### Profile game audio

Build with `-Dgarnet_profile` and attach the regular game profiler. Kino
Mixer measures active voice state, memory usage, rendering and decoder
reads. Garnet associates voice handles with cues and emitters. The
plugin writes `audio.*` counters into each recorded frame of the
`.gprof` session. The mixer publishes values alongside the sample clock
and meters. The World thread records all work since its last collection,
so several mixer blocks can contribute to a single game frame.

- Compare `render_ms` with `render_frames`. The former measures elapsed
  mixer render time, including stream reads. A `render_load_pct` of 100
  means mixing took as long as the audio it produced. This ratio excludes
  command dispatch and device callbacks. Check `underrun_frames` for actual
  missing samples on a device. Headless sessions omit that counter.
- Check `stream_read_ms` and `stream_read_frames` for decoder reads, including
  read-ahead and reads by streams that ended during this interval. The
  timings exclude opening and seeking.
- `voices` counts allocated voices, including `scheduled` ones waiting to
  start. `streams` and `sources` count streaming and custom-source voices.
  `clip_bytes` counts the stereo Float32 PCM of each distinct Sound held
  by clip voices once. `stream_buffer_bytes` counts allocated stream PCM
  buffers. Both exclude codec internals, custom source storage and caches.
- Check `skipped` for rejected cues, `errors` for failed cues or output
  errors, and `deferred_commands` for commands awaiting queue space.
- `master_peak`, `effects_peak`, `music_peak`, `dialogue_peak` and
  `ambience_peak` show the higher stereo peak in each latest bus meter
  (1.0 is full scale). Frames with no new audio omit peaks and load.

#### Voice attribution

In profiling builds, `Audio::Plugin` also records individual mixer voices
in `Session#audio_voices`. Inspect the mixer ID and voice serial together.
A scheduled or playing voice includes its bus index, source kind and current
voice gain and pan before bus processing. A completed cue carries its voice
identity even if it finished within a single frame. Rejected cues have no
voice. A voice created directly on the mixer may have no cue.

For custom integrations, call `output.profile_emitter(cue, entity)` when
issuing the cue under `{% if flag?(:garnet_profile) %}`. The World thread
keeps the original entity handle and label until completion. Pass
`transient: true` to override the owner for one frame. The audio worker
shares only numeric readings with the World thread.

### Limit audible clips

The mixer normally renders every admitted voice. Set `max_real_clips` in a
mixer file to bound the number of PCM clips mixed at once. For example, this
reserves no slots in advance, but gives dialogue first choice during a burst.

```json
{"version":1,"max_real_clips":16,"buses":[{"name":"dialogue","clip_priority":10},{"name":"sfx"}]}
```

Priorities default to zero. A higher number wins. Pass `priority:` to
`play` or `play_at` to override the bus for a cue. Ties use the current
voice gain times the strongest path to master, then the oldest voice. This
estimate includes sends and treats automated faders as open. It does not
measure decoded samples or insert output. Ranking happens at each render
segment. Starts, zero voice gain and completions can free slots within it.

Virtual clips skip sample mixing while their playhead, loops, automation and
completion times advance. They retain their PCM and still count against the
hard `max_voices` admission limit. Streams and procedural sources run outside
the clip budget. To change the policy on the mixer owner thread, use
`mixer.clip_priority(bus, 10)` or `mixer.max_real_clips = 16`. Set the latter
to `nil` to disable it. Inspect `mixer.virtual?(voice)` on active handles,
`mixer.virtual_voice_count` or the Profiler’s `audio.virtual_clips` gauge.

### Distance profiles

Pass a `Falloff` to `Output#play_at`, `SpatialMixer#play`, `SpatialMixer#place`
or a `SpatialCue`. Use the same profile with `Audio.mix_at` for predictions.

```crystal
profile = Garnet::Audio::Falloff.new(0.25, Garnet::Audio::MixCurve.new(0.0, 1.0))
wind = output.play_at(whistle, position, range: 20, falloff: profile, loop: true)
output.place(wind, next_position, range: 20)
```

Here the source stays at full gain through 5 units, reaches half gain at
12.5 and fades to silence at 20. The inner fraction is in [0, 1). Curve
handles set Bézier control heights at one and two thirds of the way **in** from the outer
edge toward the inner radius. Influence blends that curve with the usual
squared falloff. Without a profile, attenuation starts immediately and uses
the original squared curve.

`Output` remembers the profile when a listener moves or a cue is repositioned.
Pass `falloff: Garnet::Audio::Falloff.new` to restore the default. For a
direct mixer, supply the profile on each placement. Save
`profile.to_json_any.to_json` to a `.falloff.json` file and load it with
`Garnet::Audio::Falloff.from_json(File.read(path))`.

Distance profiles also load through the default `falloff` content importer.

### Listener-driven acoustic zones

An optional `acoustics` object in a mixer asset maps listener coordinates
to named snapshots. For example, with snapshots named Outdoor, Hall and
Pool, this room contains a smaller underwater region.

```json
{
  "outside": "Outdoor",
  "transition_ms": 100,
  "zones": {
    "Room": {"snapshot":"Hall","center":[0,0,0],"half_size":[10,4,8],"fade":2},
    "Water": {"snapshot":"Pool","center":[0,-1,0],"radius":3,"fade":1,"priority":1}
  }
}
```

Use world units. A zone has either a positive radius or three positive
half sizes aligned to the world axes. Fade is measured inward from the
boundary and must fit within the smallest dimension from center to face.
Zero fade switches at the boundary. Transition time smooths changes on
the mixer clock independently of distance. The default is 100 ms.

Higher priorities take their share first. Overlapping zones of equal
priority divide their combined weight proportionally, capped at one.
Unused weight goes to the outside snapshot. Multiple listeners contribute
equally to the shared mix. An empty listener list restores the outside mix.
Use scoped snapshots to leave unrelated game automation alone. A control
missing from one endpoint uses its authored mixer value there.

With an authored mixer on `Audio::Plugin` or `Output`, updates to
`output.listeners` drive the mix, including listener transforms sent by
the audio scene plugin. For direct playback, bind the already created
routes before assigning listeners.

```crystal
routes = config.apply_to(mixer)
spatial = Garnet::Audio::SpatialMixer.new(mixer)
spatial.bind_acoustics(config, routes) if config.acoustics
spatial.listeners = {listener}
```

### Spatial cues on `Output`

```crystal
output.listeners = {Garnet::Audio::Listener.from_yaw(hunter_eye, hunter_yaw)}
cue = output.play_at(roar, boss_position, range: 30, gain: 0.8, delay: 0.1, voice_limit: 96)
hum = output.play_at(engine_loop, truck_position, :ambience, loop: true)
output.place(hum, truck_position, range: 24) # each frame the truck moves
```

The World sends listener and emitter positions; placement runs on the mixer
thread with `SpatialMixer`'s falloff. When the listeners change, the mixer
re-places every playing `play_at` cue. A cue that no listener hears, that
finds no free voice, or that would exceed `voice_limit:` playing voices,
finishes at once as `CompletionKind::Skipped`. `loop: true` cues keep playing
silently out of range. `Audio.mix_at(listeners, position, range)` predicts
the same placement on the World thread. Several listeners mix by the loudest
level, as with `SpatialMixer`. `Audio::Scene` builds on this.

`send` blocks receive the mixer thread's `Engine`: `engine.bus(channel)`,
`engine.spatial`, `engine.mixer`, and any other `Mixer` method, which the
engine forwards (`send { |mixer| mixer.voice_count }` still works).

### Headless output for tests

`Audio::Headless` is an `Output` without a device or thread. Queue commands on
`headless.output`, then `headless.render(frames)` runs them and returns the
interleaved samples; `#events` returns completions, `#recording = true`
keeps every rendered sample in `#recorded`. `Audio::Plugin.new(device: false)`
mixes through one, reachable as `plugin.headless`, and `headless.last` is the
block the latest `Audio` phase rendered.

Thread ownership:

- **World thread**: systems call `Output`. The `audio.output` system (`Audio`
  phase) hands the frame's commands over and emits `CueFinished` and
  `OutputError` events. Nothing on this side touches the mixer or device.
- **Mixer thread** (default): a dedicated thread creates and exclusively owns
  the `Mixer` and `Device`. It runs commands, keeps the device queue
  `latency` deep (64 ms by default) every `period` (5 ms), drains completions
  and starts or stops the device. Frame hitches or paused simulation don't
  starve the device.
- **Host events**: the plugin subscribes to `Garnet::Lifecycle`, so
  `Suspend`/`AudioInterrupted` stop the device and `Resume`/`AudioRestored`
  restart it as soon as the driver reports them, between frames if needed.
  `Close` and world close join the thread.

`Audio::Plugin.new(device: false)` (or `GARNET_AUDIO=off`) keeps the mixer on
the world thread and renders exactly one frame of samples per `Audio` phase,
for deterministic tests and captures. If no device can open, the mixer
thread keeps the clock running in real time and emits an `OutputError`.
`Output#stats`, `#sample_clock` and `#device_running?` report the mixer
thread's state as of the last `Audio` phase. Use `Output#play_at` for
spatial audio; a `SpatialMixer` of your own must live in `send` blocks, on
the mixer thread.

## DSP effects, snapshots, variation banks, and adaptive music

- **Per-bus DSP insert racks & meters:** attach `BiquadFilter` (low-pass,
  high-pass, band-pass, notch, peaking, shelves), `Compressor` / `Compressor.limiter`,
  `DelayEffect`, or `ReverbEffect` to any bus via `mixer.add_effect(bus, effect)`.
  Call `response_db(frequency_hz, sample_rate)` on a `BiquadFilter` or
  three-band `EQFilter` to plot steady-state gain from DC to half the sample
  rate (default 48 kHz). Bypass reads 0 dB. Each stage floors nulls at
  −150 dB. Use a separate instance for UI queries while the mixer renders.
  Read per-bus peak and RMS levels after each block with `mixer.meter(bus)`.
- **Bus solo.** Call `mixer.solo([room])` to isolate an effects return, or
  pass several bus handles to hear the union of their signal paths. Only
  parent and send routes through a selected bus contribute. Voices on
  downstream buses, including master, stay silent unless they also feed a
  selected bus. Soloing master includes the entire mix. Clear the selection
  with `mixer.solo([] of Garnet::Audio::Bus)`.
  Playback clocks, effect processing and automation continue. Existing
  tails on shared returns may still ring out. Sidechains alone never open
  a path. Excluded buses supply silence to their detectors.
  `mixer.solo_path(bus)` reports `:open` without a selection, `:solo`
  for selected buses, `:source` upstream, `:return` downstream, `:through`
  between selections and `:excluded` elsewhere. Roles reflect routing,
  regardless of fader levels. Changes to routing refresh them automatically.
- **Dynamics monitoring.** On a `Compressor`, `LookaheadCompressor` or their
  limiter presets, `output_db(input_db)` predicts settled output including
  makeup gain. These are finite-ratio processors. Attack and release affect
  transients, and a limiter can exceed its nominal ceiling. After rendering,
  `dynamics_meter` reports independent stereo maxima for the whole block,
  including segments split by automation and scheduled events. `input_peak`
  and `output_peak` are linear amplitudes. `reduction_db` is the greatest
  attenuation before makeup, expressed as a positive number. Bypass passes
  both channels unchanged and reports zero reduction.
- **Mixer configs & snapshots (`.mixer.json`):** `MixerConfig` builds buses,
  DSP insert racks, and named `MixerSnapshot`s applied with synchronized control
  ramps via `mixer.apply_snapshot(snapshot, buses, 250.milliseconds)`.
- **Doppler & occlusion:** `Audio.doppler_pitch(listener_pos, listener_vel, source_pos, source_vel)`
  and `Audio.occlusion_params(occlusion)` compute radial Doppler pitch shift
  and low-pass attenuation curves.
- **Sound Variation Banks (`garnet-sfx-bank-v1`, `.sfxbank.json`):** `SfxBank`
  and `SfxBankPlayer` play grouped variations with weighted draws and shuffle cycles,
  pitch/gain jitter, sample-clock cooldowns, voice limits, scripted sequences,
  and parameter-switch triggers.
- **Time-Synced Adaptive Music Stems (`garnet-adaptive-music-v1`, `.music.json`):**
  `AdaptiveMusic` and `AdaptiveMusicPlayer` play looping stems in sample-accurate
  lockstep and schedule bar-quantized equal-power crossfades between gameplay states.

### Control how often a variation repeats

Use `mode: "shuffle"` to hear every entry once per cycle. A higher weight
makes an entry more likely to play early in the cycle. Use
`mode: "weighted_no_repeat"` when a higher weight should also make the entry
play more often. In either mode, `avoid_last` excludes the last N successful
entry choices, including across shuffle boundaries. It defaults to one.
For instance, a group with four entries and `avoid_last: 2` leaves at least
two other hits between plays of an entry.

The saved count must be a positive integer. `SfxGroup#repeat_window` caps it
at the number of entries minus one so even a single-entry bank can play.
Random, sequence and switch ignore this setting. Entries that share a clip
keep separate identities. Manual triggers and patterns on the same
`SfxBankPlayer` share history within each group. Skipped triggers do not
advance it.

### Choose which variation yields at the voice limit

Set a group's `max_voices` alongside its `voice_policy`. For example, let
new impacts replace old ones and give the outgoing sound a short fade.

```json
{
  "entries": [{"sound": "impact.wav"}],
  "max_voices": 4,
  "voice_policy": "stop_oldest",
  "voice_release_ms": 10
}
```

- `reject` (default) skips the incoming trigger when the group is full.
- `stop_oldest` replaces the earliest voice still playing in the group.
- `stop_quietest` replaces the voice with the lowest current gain before
  the bus fader. Ties favor replacing the oldest. This uses gain settings
  including spatial adjustments, without scanning the recording for loudness.

A single `SfxBankPlayer` shares each group's limit across its manual
triggers and pattern runs, including both PCM and streamed entries.
Separate players, including separate `Output#play_pattern` calls, have
independent groups. Cooldown is checked before any replacement.
`BankPlayResult#replaced` identifies the outgoing voice.

`voice_release_ms` ranges from 0 (immediate, the default) to 60000.
A fading voice leaves its group slot immediately and still occupies a
mixer slot until the fade or the clip ends. The hard mixer limit includes
pending completion events. An immediate replacement can reuse a private
pattern slot. Allow headroom for fades and manual stop events, and drain
events regularly. If no slot is available, the player reports `Mixer full`
and keeps the current sound. A failed stream open also leaves it playing.

### Play a variation pattern

A group in a `.sfxbank.json` asset can include a `pattern` object. This
example plays an indefinite sequence of footsteps on the effects bus.

```json
{
  "version": 1,
  "format": "garnet-sfx-bank-v1",
  "groups": {
    "step": {
      "mode": "switch",
      "switch_parameter": "ground",
      "switch_cases": {"grass": 0, "rock": 1},
      "entries": [{"sound": "grass.wav"}, {"sound": "rock.wav"}],
      "pattern": {"count": 0, "interval": 0.4, "jitter": 0.05,
                  "after_clip": false, "delay": 0.1, "seed": 42,
                  "dynamics": {"interval": 0.2, "curve": "smooth",
                               "gain_from": 0.6, "gain_to": 1,
                               "pitch_from": 0.95, "pitch_to": 1.1}}
    }
  }
}
```

A variation group can mix short decoded sounds and long disk streams.
Use the entry's sound name as the key in exactly one table. The same
`streams:` keyword works with `SfxBankPlayer.new`, `engine.bank_player` and
`output.play_pattern`. For example, a group named `weather` might use both
a short crack and a long rolling thunder recording.

```crystal
clips = {"crack.wav" => crack}
streams = {"roll.wav" => Garnet::Audio::MusicStream.measure(roll_path, output.sample_rate)}
cue = output.play_pattern(bank, clips, "weather", streams: streams)
```

For manual triggers and fixed intervals, `MusicStream.new(path)` needs
no prior scan. For `after_clip`, measure each streamed entry at the mixer
rate before starting the pattern. Do this during loading, outside the
mixer thread. Measurement decodes in blocks to know the exact duration.
The player accounts for the selected pitch when scheduling the next onset.
Each stream opens its file on the mixer owner when triggered, so use PCM
for frequent or latency-sensitive sounds. Streams count against group and
mixer voice limits and stay outside the PCM virtualization budget. A missing
stream ends the pattern with an error available through `run.error` or
the game's failed cue event.

Pass the loaded bank and a sound table keyed by the entry names to
the game's `Audio::Output`. The cue covers the whole run, including the
last clip. The ordinary `SfxBankPlayer#trigger` still plays just once.

```crystal
steps = output.play_pattern(bank, sounds, "step", parameters: {"ground" => "grass"}, intensity: 0.0)
# As movement speed changes, update this cue without starting another one.
output.pattern_intensity(steps, 0.75)
# On a change of terrain
output.pattern_parameter(steps, "ground", "rock")
# When the character stops
output.stop(steps)
```

- `delay` and `interval` are in seconds, up to 10. By default the first
  attempt is immediate and the interval is 0.4. Intervals start at 0.05.
  With `after_clip`, the interval starts after the pitched, resampled
  clip ends and may be zero for gapless playback.
- `jitter` ranges from 0 to 0.9 and scales the interval symmetrically.
  A seed makes timing and variation choices reproducible from a fresh
  player. Omit it for a different run each time.
- Optional `dynamics` maps intensity from 0 to 1. At 0 the interval is
  the base pattern's interval, at 1 it is `dynamics.interval`. Both use
  the same limits. Choose `linear` (default), `smooth`, `ease_in` or
  `ease_out`. Gain (0–1) and pitch (0.1–4) endpoints default to 1.
  They multiply group and entry values before jitter and clamping.
  Use `pattern.at(0.5)` to inspect the midpoint.
- The change takes effect when the mixer processes the command. The next
  trigger retains the fraction of the interval already elapsed and the
  current random timing offset. A start delay or playing clip keeps its
  length. With `after_clip`, only the gap changes. Each new voice takes
  its gain and pitch at trigger time. On the mixer thread, set
  `run.intensity = 0.75` on the result of `SfxBankPlayer#start_pattern`.
- `count` is 1–128 attempts, default 8. Zero loops until stopped.
  Cooldowns and voice limits consume attempts. A skipped gapless
  trigger retries after 5 ms when more attempts remain.
- Each output cue owns its player and sends one `CueFinished` event.
  A run with every attempt suppressed reports `Skipped`. For shared
  group limits, use `engine.bank_player(bank, sounds)` inside
  `output.send` and keep that player on the mixer thread.
- On the mixer owner, `player.start_pattern("step")` returns a
  `BankPlayback` with attempt and skip counts. Pass a `BankPattern` as a
  second argument for temporary overrides or `observer:` for per-attempt
  results. Observers run synchronously during playback. Keep them short
  and avoid reentering the mixer. Use `run.stop(tails: true)` to finish
  sounds already in progress. Pattern voices do not enqueue individual
  completion events.

### Schedule interactive music

A music asset can include a `transitions` array. For example, this pair
brings in combat on a bar boundary, with a drum pickup half a beat earlier.
Other destinations use a one-beat linear fade at the next beat.

```json
[
  {"from":"explore","to":"combat","grid":"bar","count":1,
   "accent":"fill.wav","lead_beats":0.5,"fade_beats":2,"curve":"equal_power"},
  {"from":"*","to":"*","grid":"beat","fade_beats":1,"curve":"linear"}
]
```

Key sounds by their authored paths. Stems and one-shot accents can use
either decoded clips or streams. Each streamed voice opens its own decoder.
If both tables contain the same path, the stem streams and the accent uses
the decoded clip. This lets a short pickup start without a file open.

```crystal
streams = {} of String => Garnet::Audio::MusicStream
anchors = music.loop_sounds
names = music.stems.map(&.sound) + music.transitions.compact_map(&.accent)
names.uniq!.each do |name|
  next if clips.has_key?(name)
  path = paths.fetch(name) { raise "Missing music asset #{name}" }
  streams[name] = if anchors.includes?(name)
                    Garnet::Audio::MusicStream.measure(path, mixer.sample_rate)
                  else
                    Garnet::Audio::MusicStream.new(path)
                  end
end
player = Garnet::Audio::AdaptiveMusicPlayer.new(music, clips, mixer, streams: streams)
player.start
```

Here `clips` contains the short sounds loaded in advance and `paths` maps
the other names to files. Prepare the table during loading. `measure` reads a loop anchor in blocks
to count its exact frames after resampling. It yields the running count
to an optional block for cancellation or progress. Repeat the measurement
if the recording or mixer rate changes. Other stems and accents need no scan.
Playback uses the same decoder buffers and seek behavior as `play_stream`.

Call `player.transition_to("combat")`
on the mixer owner. It returns the scheduled frame and fade duration in
frames. Continue draining mixer completion events for one-shot accents.

- Matching order is exact pair, any source to this destination, this source
  to any destination, then the global rule. Missing rules retain the
  one-bar grid and two-beat equal-power fade. The `quantize_bars` and
  `crossfade_beats` keywords override the respective asset settings.
- `grid` supports `now`, `division` (one beat divided by `count`), `beat`,
  `bar` and `loop`. The last three use intervals of `count` units, from 1
  to 1024. For `loop`, set `anchor` to a stem name. Its decoded duration
  determines the boundary. All stems keep running at their own loop lengths.
- An accent plays once on the song bus. A positive `lead_beats` reserves
  time before the fade, moving it to the first boundary that fits. With
  `now`, the pickup starts immediately. Use a zero fade for a hard cut.
- `source_state` stays on the outgoing state until the boundary.
  `current_state` is the requested destination. Retargeting before the
  boundary replaces the pending fade and stops its pickup. An in-progress
  fade continues up to the next change. `stop` releases stems and accents.

To resolve an accent only when its rule is selected, pass
`accent_stream: Garnet::Audio::MusicStream.new(path)` to `transition_to`.
This overrides the pickup for that change only. If opening a replacement
fails, the previous pickup and transition stay scheduled. A successful
replacement reuses the slot, even at the voice limit.

### Drive adaptive music from the game

With `garnet-audio/plugin`, queue a whole song through the world's
`Audio::Output`. Prepare loop anchors at `output.sample_rate` and pass
the same lookup tables as above.

```crystal
cue = output.play_music(music, clips, streams: streams, state: "explore")
# When combat starts, use the authored rule and grid.
output.transition_music(cue, "combat")
# To return immediately with a one-beat fade, override the timing.
output.transition_music(cue, "explore", quantize_bars: 0, crossfade_beats: 1.0)
# When leaving the level, release every stem and pickup in this cue.
output.stop(cue)
```

Issue the changes as gameplay events occur. Commands run in order on the
mixer owner. Two requests before a boundary retarget the pending change.
The cue takes a copy of the authored states and source lookups when queued.
It uses the authored mixer bus, then the matching built-in channel, then
master. Use mixer controls for level changes across the song.

Stopping emits one `CueFinished` with `Stopped`. A failed start or lost
stem releases the other voices and reports `Failed`. A rejected transition
or a pickup decoder error reports `OutputError` while the stems continue.
The game output drains individual pickup completions internally.

### Sequence independent recordings

An adaptive music asset can also include a `playlist`. Use the playlist
for consecutive sections and the stem player for layers that run together.
Each section names its clip, tempo, start offset in beats and optional
length in beats. Omit the length to play to the end of the recording.
For example, at 120 BPM, `entry_beats: 2` skips the first second.
The tempo sets the timing grid and leaves the recorded pitch and speed alone.

Use the game's `Output` to play the same playlist you audition in Sound.
Measure each unique recording once when loading the level. Omit `start:`
to begin at the first section, or pass the section name.

```crystal
list = music.playlist || raise "Choose a song with a playlist"
streams = list.sounds.to_h do |sound|
  {sound, Garnet::Audio::MusicStream.measure(paths[sound], output.sample_rate)}
end
cue = output.play_playlist(music, streams, start: "Intro")

# When combat starts, enter the chorus on the next bar.
output.queue_section(cue, "Chorus", "bar")
```

Use `"beat"` for a faster response or `"end"` (the default) to finish
the current section. Another request replaces the destination.
Call `output.cancel_jump(cue)` to restore the authored order. Each cue has
its own playhead and uses the song's bus. `output.stop(cue)` closes the
recordings for that cue, including any outgoing fade.

After the audio phase, `output.playlist_status(cue)` returns an immutable
reading or `nil` if playback has yet to start or has ended. Read `section`,
`sound`, `bpm`, `position`, `queued` and `remaining` to follow a jump.
During the overlap, `outgoing`, `curve`, `fade_frames` and `fade_remaining`
describe the fade. Frame counts follow the mixer timeline. Device buffering
can delay what you hear. Schedule jumps through the cue to hit a musical
boundary even when game frames arrive late.

Missing playlists and unknown starting sections raise `ArgumentError` on
the world thread. Failed starts, natural finishes and stops report
`CueFinished`. A bad jump reports `OutputError` and preserves the prior plan.

For direct mixer access, the same sequence can run as a `PlaylistSource`.

```crystal
list = music.playlist || raise "Choose a song with a playlist"
streams = list.sounds.to_h do |sound|
  {sound, Garnet::Audio::MusicStream.measure(paths[sound], mixer.sample_rate)}
end
source = Garnet::Audio::PlaylistSource.new(list, streams, mixer.sample_rate,
  beats_per_bar: music.beats_per_bar)
voice = mixer.play_source(source, bus: music_bus)
source.queue("Chorus", "bar")
```

Measure the recordings during loading. Each playlist supports up to 64
uniquely named sections. The source opens a decoder per distinct sound
before playback, plus a second cursor for each sound with an outgoing
fade so it can overlap itself. The playlist uses one mixer voice.
Pass `start:` to begin at a zero-based
section index. Setting `loop` on the playlist wraps the last section to
the first. An explicit jump takes precedence over the normal order.

Call `queue` on the mixer owner thread with `beat`, `bar` or `end` (default).
The next beat or bar is relative to the current section's entry, using
its tempo. The end of the section is the latest possible jump. Another
request replaces the pending jump. Use `cancel_jump` to restore normal order.
Set `fade_beats` on the outgoing section to overlap recordings. Zero
(the default) cuts directly. Choose `curve` of `equal_power` (default)
or `linear`. A one-beat fade at 120 BPM overlaps half a second. During
automatic playback and `end` jumps that overlap ends at the outgoing
section's last frame. A beat or bar jump starts the overlap on the grid,
shortening it to the audio left. If the grid falls at or past the end,
the jump cuts at the end. A running fade finishes before another can
start. Short clips limit the overlap to keep each section moving forward.

`current` changes at the beginning of the overlap. `remaining` counts
frames to the next handoff or end. During a fade, `outgoing` identifies
the prior section, and `fade_frames` and `fade_remaining` report the
actual duration and remaining overlap at the mixer rate.
Seek costs depend on the codec. The mixer closes the source
on completion or stop. Close it yourself if you never submit it.

### Drive an authored mixer from the game

Pass a loaded `MixerConfig` to `Audio::Plugin.new(mixer_config: config)`
or `Audio::Output.new(mixer_config: config)` for offline rendering. The
plugin copies and validates the routing before it starts the audio thread.
It maps built-in channels to `master`, `music`, `effects` (or `sfx`),
`dialogue` and `ambience`. Missing channels get a direct bus to master.
Additional authored buses are available by name in `output.send` via
`engine.bus("hall")`.

```json
{
  "version": 1,
  "buses": [
    {"name": "music", "duck": {"source": "dialogue", "threshold_db": -36,
      "depth_db": 12, "attack_ms": 10, "release_ms": 250}},
    {"name": "dialogue"},
    {"name": "sfx"}
  ],
  "snapshots": {
    "calm": {"name": "calm", "bus_gains": {"music": 0.4, "sfx": 1}},
    "battle": {"name": "battle", "bus_gains": {"music": 0.9, "sfx": 0.8}}
  },
  "parameters": {
    "danger": {"from": "calm", "to": "battle", "transition_ms": 200, "curve": "smooth"}
  }
}
```

Call `output.mix_parameter("danger", 0.75)` when danger changes. The
value ranges from zero to one. The transition starts at the current values.
Choose `linear` (default), `smooth`, `ease_in` or `ease_out` for its timing.
The curve shapes the transition over time. The final blend still uses
the supplied gameplay value. For several snapshots use
`output.blend_snapshots({"calm" => 1.0, "battle" => 3.0}, Audio::Tween.linear(0.2))`.
Weights are relative. A missing control falls back to the authored value.
Controls absent from all selected snapshots keep their current automation.

Use `config.capture_snapshot("Hall")` to capture the authored faders, send
levels and continuous insert settings, including their defaults. To store
a sparse snapshot, include only the values you want to change. For example,
on a mixer with a send from sfx to Hall and reverb in Hall's first slot:

```json
{
  "name": "Cavern",
  "bus_gains": {"sfx": 0.6},
  "gain_curves": {"sfx": {"early": 0, "late": 0}},
  "sends": [{"bus": "sfx", "target": "Hall", "gain": 0.7,
             "curve": {"early": 1, "late": 1}}],
  "inserts": [{"bus": "Hall", "index": 0, "type": "reverb", "param": "mix", "value": 0.8,
               "curve": {"early": 0, "late": 1}}]
}
```

Each captured control can shape its own transition into the snapshot.
In this example, halfway through the fade the sfx gain has moved 12.5%
of the way, the send 87.5% and the reverb mix 50%. The controls share
the scheduled start and duration. Instant recall still sets the final values.

`early` and `late` are the heights of cubic Bézier handles at one third
and two thirds of the fade. Both heights and optional `influence` (default 1)
range from 0 to 1. A control without a curve uses the transition easing.
With game parameters or weighted blends the same weights mix the curves,
including the default easing for any missing share. Curves affect timing
only. In Crystal, assign `snapshot.curves["sfx"] = MixCurve.new(0.0, 0.0)`
or use a `SendTarget` or `InsertTarget` key for the other controls.

Use `EffectConfig.live_control?(type, param)` to check a setting.
Delay length, lookahead, impulse construction, smoothing time, waveshaper
drive, bit depth, bypass and discrete choices stay on the rack. The mixer
retains the same DSP instances and delay history throughout a transition.

Ducking reads the source's post-fader stereo peak per sample. The target
moves toward the requested attenuation above threshold and returns to unity
below it. Attack and release are exponential time constants in milliseconds,
with zero for immediate response. Reduction applies after the target's
inserts and before its sends. The sidechain carries no audio. Routing cycles
are rejected across parent, send and detector connections. Inspect the
current linear multiplier with `mixer.duck_gain(bus)`.

### Play a procedural sound patch

A `.soundpatch.json` asset describes a stereo signal graph. Create one in
Workshop's Sound tab or load the JSON with `Garnet::Audio::SoundPatch.from_json`.
With the audio plugin, the starter patch exposes its pitch in hertz.

```crystal
patch = Garnet::Audio::SoundPatch.from_json(File.read("assets/audio/chime.soundpatch.json"))
cue = output.play_patch(patch, parameters: {"pitch" => 330.0})
output.patch_parameter(cue, "pitch", 660.0, frames: 2400)
# Stop a sustained patch when its game object disappears.
output.stop(cue)
```

Parameters use the node ID as their stable key. Each play gets its own
oscillators, filter history, seeded noise and parameter ramps. A ramp lasts
the specified number of mixer frames, so 2,400 frames take 50 ms at 48 kHz.
Duration is in seconds, up to 600. Zero sustains until stopped or the
outer Output receives a `finish` event. The output
routes to the named mixer bus, defaulting to `sfx`.

For clip nodes, map each authored clip path to a decoded `Sound` in the
second argument or to a file in `streams:`. Use PCM for frequently repeated
short hits and stream long recordings. An explicit PCM entry takes priority.
Only nodes feeding the output need a mapping.

```crystal
files = {"sea.wav" => Garnet::Audio::MusicStream.new("assets/audio/sea.wav")}
cue = output.play_patch(patch, {"bell.wav" => bell}, streams: files)
```

Each streamed node has an independent cursor, even when two nodes use the
same file. The mixer opens and primes files on first render, including
nodes waiting for a trigger. It decodes at the mixer rate and discovers
the loop boundary at EOF. No duration scan or full PCM copy is required.
Each node uses 32 KiB of stereo read-ahead plus decoder storage. Opening,
refilling and rewinding run on the mixer thread, so slow storage can affect
render time. A missing or empty file fails the cue.

`PatchSource.new` accepts the same clip maps for offline rendering. Keep
the render rate fixed for streamed patches. Inspect `stream_count` for the
number of streamed nodes and `stream_buffer_bytes` for their allocated PCM
buffers. The mixer closes its sources automatically. When calling `render`
directly, close the source if you stop early.

#### Inspect a signal during rendering

Use a probe on the thread that owns a `PatchSource`. Attach it before
rendering or switch nodes between blocks. A probe reads the running graph
without changing its connections, evaluating a second voice or routing
the signal to the speakers.

```crystal
source = Garnet::Audio::PatchSource.new(patch)
trace = source.probe("pitch", capacity: 4800)
source.render(Slice(Float32).new(960), 48000)
trace.size.times do |i|
  left, right = trace[i]
  puts({trace.first_frame + i, left, right})
end
source.clear_probe
source.close
```

Pass an active node ID, a subpatch instance for its output, or a
qualified path such as `bell.pitch` or `clip.finished`. Triggers appear
as one on both channels on the exact firing frame, zero otherwise.
The terminating trigger can occur one frame beyond the last audible
sample. Signal values retain their native range, including control
values above one. Disconnected nodes are unavailable.

The buffer holds the latest 4,096 frames by default, up to 65,536.
Index zero is the oldest retained frame. Read `sample_rate` after
rendering. Set `trace.paused = true` to hold the display while playback
continues. Resuming after a gap starts a fresh trace. Replacing or
clearing a probe leaves its last samples readable.

To inspect two points on the same playback, pass a second path as
`reference`. Both buffers observe one evaluation of the graph, so a noise
source or shuffled trigger produces the same choices for both.

```crystal
mix = source.probe("out", reference: "bell", capacity: 4800)
bell = source.reference_probe || raise "Missing reference probe"
source.render(Slice(Float32).new(960), 48000)
mix.paused = bell.paused = true
```

Each buffer has its own pause state and the requested capacity. Compare
samples at the same absolute frame (`first_frame + index`). A terminating
event can advance the event buffer one frame past a signal buffer.
An invalid path leaves the current pair intact. Calling `probe` without a
reference returns to single capture. `clear_probe` releases both taps.

#### Play a Workshop preset

Select a variation by its saved name with `preset:`. This plays the
current graph with the preset's starting values, automation curves, trigger
hits and length limit. Pass the same clip maps as for ordinary playback.
Omit `preset:` for the patch defaults.

```crystal
# After using Keep as preset in Workshop and saving the patch
cue = output.play_patch(patch, preset: "Performance 1")

# Prepare a frequently used variation once, then reuse it across voices
plan = patch.preset("Performance 1", output.sample_rate)
other = output.play_patch(patch, preset: plan, parameters: {"pitch" => 220.0})
```

Use `patch.preset_names` to discover saved names. Only the requested
variation is validated. An unknown name, a removed control or an invalid
key raises `ArgumentError` before queuing a cue. A prepared plan belongs
to one patch instance and mixer rate. `plan.stream_all?` reports Workshop's
loading preference. The game still controls which clips it supplies as
streams or decoded PCM.

- Explicit starting parameters override preset defaults and frame-zero
  keys. Gameplay can still change a running cue. The next scheduled step
  or ramp on that control takes over when it starts.
- Each cue has its own clock. An Output finish event can end it early.
  Trigger hits share the per-input queue with gameplay triggers.
- Workshop times are in 48 kHz frames. At other rates, deadlines round to
  the nearest mixer frame within the preset. If keys coincide, the last
  one wins. Coincident hits on one trigger fire once.
- For offline playback use `PatchSource.new(patch, preset: plan)`.
  A name passed directly to `PatchSource` uses 48 kHz. Render at the
  plan's sample rate.

#### Fire events inside a patch

Connect a `trigger` node's `out` to the `trigger` input of a clip or
envelope. A wired node waits silently for the first hit and restarts
on each hit. Leave that port unwired for the usual start on play.
One trigger can drive several nodes. Event and signal wires are typed
separately. Trigger pins have no numeric property.

```crystal
# The patch contains a Trigger node with ID "strike".
cue = output.play_patch(patch)
output.patch_trigger(cue, "strike")
output.patch_trigger(cue, "strike", at_frame: 24000_i64)
```

Omitting the frame fires on the next sample rendered after the command
arrives. An explicit frame counts from zero in this voice, in mixer frames.
Queue events ahead of playback. A past frame, unknown or disconnected
trigger, or more than 256 pending frames per input raises an argument error
on `PatchSource` and produces an `OutputError` through the plugin. Hits at
the same frame coalesce. Stopping the voice discards pending hits.

- `trigger` fires manually and optionally at frame zero (`on_play: 1`).
- `trigger_repeat` fires immediately at `start`, then once per `interval`
  in seconds (0.001–60, sampled at each hit). An unwired start runs from
  frame zero. A new start resets the beat. `stop` wins on the same frame.
  The clock keeps fractional frames, rounding each deadline to the nearest
  sample with ties to even.
- `trigger_delay` schedules one hit after `delay` seconds (0–60). A new
  `trigger` replaces a pending hit. `cancel` wins on the same frame.
- `trigger_merge` fires on either `a` or `b`. Inspect counts and last
  fired frames with `PatchSource#trigger_state` on the mixer owner.

The v1 format uses a `nodes` object keyed by ID and an `edges` array.
An edge such as `{"from":["tone","out"],"to":["output","signal"]}`
replaces the destination's fixed input value. A minimal playable file is

```json
{
  "format": "garnet-sound-patch-v1", "version": 1, "duration": 0.25,
  "nodes": {
    "tone": {"type":"sine","properties":{"frequency":440}},
    "output": {"type":"output","properties":{"gain":0.1}}
  },
  "edges": [{"from":["tone","out"],"to":["output","signal"]}]
}
```

`PatchOp#pins` describes each node's defaults, ranges and connectable inputs.
`PatchOp#output_ports` maps each output name to its signal or trigger type.
A patch has one output and at most 128 nodes. Loading rejects cycles, duplicate
input drivers, invalid ports and invalid settings even in disconnected branches.
To render offline use `Headless` or pass a fresh `PatchSource` to
`Mixer#play_source` for each voice.

#### Route events inside a patch

For footsteps, connect one gameplay `trigger` to `trigger_shuffle.trigger`,
set `steps` to the number of clips, then wire `a`, `b`, `c` and so on to
each clip's trigger input. Mix the clips together. Each footstep plays
one variation. Use `trigger_sequence` for a fixed order or drive its
trigger with `trigger_repeat` for a rhythmic pattern.

Each router has a numeric `out` and separate trigger ports. A pulse
reaches all connected inputs on the same sample. A control supplied as
a stereo signal uses its left channel.

| Node | Behavior |
| --- | --- |
| `threshold` | Starts low. Fires `rise` when `signal` reaches or exceeds `threshold`, even on the first sample. Fires `fall` when it drops strictly below `threshold` minus `hysteresis`. The held output is 1 while high and 0 while low. |
| `trigger_branch` | Each `trigger` fires `yes` if `condition` is at least 0.5 or `no` otherwise. The output holds the last decision as 1 or 0. |
| `trigger_sequence` | Each `trigger` fires the next letter from `a` through the selected number of steps, then the sequence repeats. |
| `trigger_shuffle` | Each `trigger` draws one unused letter. Every letter plays once per cycle. With two or more choices, consecutive cycles never repeat the same letter at their boundary. |

Sequence and shuffle wait for a hit. They hold the chosen step number
(1–8) on `out`, or 0 before the first hit. Both fire `done` together
with the final letter of each cycle. Connecting `done` to Output's
`finish` ends the voice **before** that sample plays. To hear a final
clip through its tail, use the clip's `finished` event instead.

- `steps` defaults to 4. At each hit, the router clamps it to 1–8 and
  rounds to the nearest integer, with ties to even. A change in count
  starts a fresh cycle.
- `reset` clears the selection and discards the current cycle. If a hit
  arrives on the same sample, reset runs first. Shuffle continues its
  random stream across resets. Replaying a voice with the same patch
  seed, qualified node ID and events reproduces the order. Changing
  a sibling's hits or adding noise leaves that order alone.
- For example, inspect `source.trigger_state("feet.done")` for a router
  called `feet`, or probe `feet.a` for a pulse trace and `feet` for the
  selected step number.

#### Drive pitch and loudness together

Fan out the same parameter to several inputs to give gameplay one control
over a sound. For example, create an `intensity` parameter from 0 to 1
and connect its `out` to the `signal` of two `map_range` nodes.

- For pitch, set the output range to 57–69. Connect it through `quantize`
  (step 1) to the `note` input of `note_to_frequency`, then connect the
  result to a sine oscillator's `frequency`. This plays the notes from
  A3 to A4. Omit `quantize` for a continuous slide.
- For volume, set the other output range to −36 through −6. Connect it
  to the `decibels` input of `db_to_gain`, then connect the result to the
  output's `gain`. Wire the oscillator to the output's `signal`.

Calling `game.output.patch_parameter(cue, "intensity", 1.0, frames: 4800)`
ramps both branches together over 100 ms at 48 kHz. Each branch can also
shape its own timing. Insert `smooth` before the volume mapping to soften
sudden changes, or `sample_hold` before the pitch mapping with a
`trigger_repeat` wired to `trigger` to change notes on the beat.

| Node | Behavior |
| --- | --- |
| `map_range` | Clamps the signal to the input range, raises the resulting fraction to `curve` (default 1), then scales it to the output range. Either range can run backwards. Equal input endpoints give `output_min`. |
| `quantize` | Snaps to the nearest multiple of `step` relative to `origin`. Half steps go to the even step index. Set `step` to zero to bypass. |
| `smooth` | Starts at the first sample. Independent `rise` and `fall` time constants in seconds close about 63% of the gap in one time constant. Zero follows immediately. |
| `sample_hold` | Captures both channels on the first frame and again on each trigger. Holds the last pair between hits. |
| `note_to_frequency` | Converts fractional MIDI notes 0–127 to Hz. Set `tuning` to A4 in Hz (default 440). |
| `semitones_to_ratio` | Converts −48 to +48 semitones into a multiplier. For example, +12 doubles the playback rate. |
| `db_to_gain` | Converts dB to linear gain. Values at or below −120 dB give silence. The conversion caps at +24 dB and the output node limits its gain to 1. |

#### Trim a patch clip and release its loop

Clip nodes can use a slice of a longer recording. Set absolute times in
seconds, measured from the start of the file before applying speed. The
runtime rounds to the nearest decoded frame. Starts are inclusive and ends
are exclusive. These settings leave the source recording unchanged.

```json
{"type":"clip","properties":{"clip":"pluck.wav","start_time":0.05,"end_time":2.1,
 "loop":1,"loop_start":0.4,"loop_end":1.6}}
```

The first pass starts at 0.05 seconds. Each wrap goes back to 0.4, skipping
the attack. Send a trigger to `release` to stop wrapping and hear the rest
through 2.1 seconds. A new `trigger` restarts the attack and rearms the loop.
A release on the wrap frame takes the tail. A simultaneous stop silences
the clip immediately.

Zero or absent trim endpoints mean the start and end of the file. Zero or
absent loop endpoints inherit the corresponding trim boundaries. Loop
points must form a nonempty range within the trim. With looping off, only
the trim affects playback. PCM and streamed playback both interpolate
across the loop seam. A shorter file ends at EOF, and an unreachable start
or active loop point fails playback.

#### Chain clips on playback events

Connect one clip's `finished` port to the next clip's `trigger` to make
a gapless handoff. Route both audio outputs through Add. Connect the last
clip's `finished` to the root Output's `finish` to release the voice and
receive one normal cue completion. For example, these edges play an intro
and a tail in sequence.

```json
[
  {"from":["intro","out"],"to":["sum","a"]},
  {"from":["intro","finished"],"to":["tail","trigger"]},
  {"from":["tail","out"],"to":["sum","b"]},
  {"from":["sum","out"],"to":["output","signal"]},
  {"from":["tail","finished"],"to":["output","finish"]}
]
```

- `finished` fires once on the first frame past a non-looping clip.
  Playback speed, resampling and retriggers determine the actual boundary.
- `looped` fires on the first frame of each wrap, at most once per mixer
  frame. Use it to layer a hit on a repeating bed.
- A hit on `stop` silences a playing clip immediately and fires `stopped`.
  Stopping a silent clip does nothing. Stop wins over a simultaneous start.
  A new trigger restarts playback and supersedes a pending end or wrap.

The same rules apply to PCM and streamed clips. The voice ends before
emitting the frame that receives `finish`. A positive duration still caps
playback. Only the root Output controls the voice lifetime. To inspect
events use `PatchSource#trigger_state` with keys such as `intro.finished`
or `instrument.bed.looped` for a clip inside a subpatch.

`PatchSource.stream_buffer_bytes` measures live read-ahead memory.
`peak_stream_buffer_bytes` keeps the high-water mark even if the patch
finishes and frees both stereo channels during its first render.

#### Hold and release a note

To preview a stage in an inspector, use
`PatchSource.adsr_level(start, target, fraction, curve)` with a fraction
from zero to one. This uses the same Melody Bay interpolation as playback.

Use an `adsr` node to control one input of a Multiply node and connect an
oscillator or loop to the other. The original `envelope` remains a one-shot.
Wire Trigger nodes named `press` and `lift` to `trigger` and `note_off`.
An unwired attack starts on play. The sustain lasts until a note off or
the voice ends. Use duration 0 for an indefinite hold.

```crystal
cue = output.play_patch(patch)
output.patch_trigger(cue, "press", at_frame: 0_i64)
output.patch_trigger(cue, "lift", at_frame: 48000_i64)
```

Attack, decay and release are in seconds (0–10). The sustain level is
0–1. Each stage reads its time and curve when it starts. Decay also reads
the sustain level. The `attack_curve`, `decay_curve` and `release_curve`
exponents range from 0.1 to 8. A value of 1 is linear. Larger values
delay the change, smaller values front-load it.

The `peak`, `sustained` and `finished` triggers fire on entry to decay,
sustain and silence, respectively. Zero-length stages can coincide.
Connect `finished` to Output's `finish` to end a single-note cue after
the fade. Leave it open for a reusable voice. Releasing early starts
the fade at the current level. A new press attacks from the current
level and cancels an outstanding completion. Note off wins a tie.

#### Reuse a patch as a node

A graph can embed a saved sound patch once and use it multiple times.
The Sound editor writes a `subpatches` object keyed by local definition
name. Each entry contains `patch` (a complete sound patch document) and
optionally `source` (the project asset GUID used for editor refresh).
A definition named `bell` gives the parent a `patch:bell` node type.

- An instance such as `"high":{"type":"patch:bell","properties":{"pitch":880}}`
  accepts one input per active top-level Parameter and Trigger in the child.
  Port names are child node IDs. Wire the instance's `out` to a signal pin.
- An unconnected parameter inherits the source default unless overridden
  on the instance. Gameplay can address it as `high.pitch`. Likewise,
  `output.patch_trigger(cue, "high.strike")` fires only that instance.
  Nested paths work the same way. A wire takes over the corresponding
  control, including the trigger's on-play behavior. A parameter reads
  the driving signal's left channel, clamped to the child range.
- Each instance keeps separate phase, filter, clip and trigger state.
  The child Output still applies its gain. The outer voice owns duration,
  bus and random stream. All clip paths are relative to the outer asset.
- `SoundPatch#nodes` retains the authored graph. Use `#pins(id)` for its
  dynamic ports and `#program` to find all clips or live controls feeding
  playback. Compilation expands instances before rendering. The limit
  is 128 nodes after expansion, including disconnected instances, and
  eight levels of nesting. No project lookup runs on the audio thread.
