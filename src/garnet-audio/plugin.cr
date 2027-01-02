require "garnet-runtime"
require "garnet-jobs/pipeline"
require "garnet-jobs/owner_thread"
require "../garnet-audio"
require "./playlist_cues"

module Garnet::Audio
  # Identifies a sound started through `Output`. Unlike a `Voice`, a cue is
  # assigned on the world thread, so it is usable immediately.
  record Cue, id : UInt64

  # Emitted into the world when a cue finishes, is stopped or fails.
  record CueFinished, cue : Cue, kind : CompletionKind, error : String? = nil

  # Emitted into the world when a command or the output device fails on the
  # mixer thread. Playback continues where possible.
  record OutputError, message : String

  # Marker resource installed on a `Garnet::World` by offline capture harnesses
  # (`App::Capture`) so `Audio::Plugin` mixes deterministically on the world
  # thread instead of opening a hardware playback device.
  struct OfflineCapture
  end

  # Mix group a cue plays on. Each is a bus under the master bus.
  enum Channel
    Master
    Music
    Effects
    Ambience
    Dialogue
  end

  # Stereo peak/RMS meters indexed by `Channel#value`.
  alias ChannelMeters = StaticArray(BusMeter, 5)

  # The world-side audio interface, installed as a resource by `Audio::Plugin`.
  #
  # Every method only records a command, so it is safe and cheap to call from
  # any system on the world thread. Commands reach the mixer in the `Audio`
  # phase of the same frame, in call order. Arguments are validated
  # immediately; a failure on the mixer thread (for example a missing stream
  # file) arrives as an `OutputError` or `CueFinished` event.
  class Output
    # :nodoc:
    # Command payloads. Plain values, so queuing one doesn't allocate.
    module Op
      record Play, cue : Cue, sound : Sound, channel : Channel, gain : Float32, pitch : Float32, pan : Float32,
        loop_frames : Tuple(Int32, Int32)?, delay : Float64 = 0.0, priority : Int32? = nil
      record PlayAt, cue : Cue, sound : Sound, channel : Channel, position : Position, range : Float64,
        gain : Float32, pitch : Float32, delay : Float64, voice_limit : Int32, looping : Bool, falloff : Falloff, priority : Int32? = nil
      record Place, cue : Cue, position : Position, range : Float64, gain : Float32, falloff : Falloff?
      record Listeners, count : Int32
      record ListenerAt, listener : Listener
      record Stream, cue : Cue, path : String, channel : Channel, gain : Float32, pan : Float32, looping : Bool, region : StreamRegion?, pitch : Float32 = 1_f32
      record Stop, cue : Cue
      record Gain, cue : Cue, gain : Float32
      record Pan, cue : Cue, pan : Float32
      record Pitch, cue : Cue, pitch : Float32
      record Occlusion, cue : Cue, amount : Float32
      record Volume, channel : Channel, gain : Float32, tween : Tween = Tween.instant
      record ClockStart, clock : ClockHandle
      record ClockPause, clock : ClockHandle
      record ClockStop, clock : ClockHandle
      record ClockSetSpeed, clock : ClockHandle, speed : ClockSpeed, tween : Tween
      record ModulatorSet, mod : ModulatorHandle, value : Float64, tween : Tween
      record Send, block : Proc(Engine, Nil)
    end

    # A command for the mixer thread, applied by `Engine#apply`.
    alias Command = Op::Play | Op::PlayAt | Op::Place | Op::Listeners | Op::ListenerAt | Op::Stream | Op::Stop |
                    Op::Gain | Op::Pan | Op::Pitch | Op::Occlusion | Op::Volume |
                    Op::ClockStart | Op::ClockPause | Op::ClockStop | Op::ClockSetSpeed |
                    Op::ModulatorSet | Op::Send

    @pending = [] of Command
    @next_cue = 0_u64
    # Playback statistics from the device, when one is open.
    getter stats : PlaybackStats? = nil
    # Mixer sample clock as of the last `Audio` phase.
    getter sample_clock = 0_u64
    # Reports whether a hardware device is playing.
    getter? device_running = false
    # Per-channel stereo peak/RMS meters as of the last `Audio` phase.
    getter channel_meters : ChannelMeters = ChannelMeters.new(BusMeter.new)
    # Output sample rate.
    getter sample_rate : Int32

    # :nodoc:
    @mix : MixerConfig?
    @zones : ZonePlayback?

    def initialize(@sample_rate : Int32 = SAMPLE_RATE, *, mixer_config : MixerConfig? = nil)
      if config = mixer_config
        # Validate before starting a worker and detach from mutable asset arrays.
        @mix = copy = MixerConfig.from_json(config.to_json_any.clone)
        probe = Mixer.new(@sample_rate)
        copy.apply_to(probe)
        @zones = ZonePlayback.new(copy) if copy.acoustics
      end
    ensure
      probe.try(&.close)
    end

    # :nodoc:
    def mixer_config : MixerConfig?
      @mix.try { |config| MixerConfig.from_json(config.to_json_any.clone) }
    end

    # Plays *sound* on *channel* and returns its cue. See `Mixer#play`.
    #
    # *delay* (seconds or a `Time::Span`) starts it that much later on the
    # mixer's sample clock, counted from when the mixer receives the command.
    def play(sound : Sound, channel : Channel = Channel::Effects, *, gain raw_gain : Number = 1_f32, pitch raw_pitch : Number = 1_f32,
             pan raw_pan : Number = 0_f32, loop_frames : Tuple(Int32, Int32)? = nil, delay : Time::Span | Number = 0, priority : Int32? = nil) : Cue
      gain, pitch, pan = raw_gain.to_f32, raw_pitch.to_f32, raw_pan.to_f32
      check_gain(gain)
      check_pan(pan)
      check_pitch(pitch)
      cue = next_cue
      @pending << Op::Play.new(cue, sound, channel, gain, pitch, pan, loop_frames, seconds(delay), priority)
      cue
    end

    # Plays *sound* at world-space *position*, placed relative to the
    # listeners set with `#listeners=`, and returns its cue.
    #
    # Placement runs on the mixer thread with the selected *falloff*
    # over *range* units (squared by default): *gain* is scaled by the strongest
    # listener's level and panned by their weighted direction. A cue that no
    # listener hears, that finds no free voice, or that would exceed
    # *voice_limit* voices playing at once, is skipped: it finishes at once
    # with `CompletionKind::Skipped`. With *loop*, the whole sound loops and
    # plays even while inaudible, so `#place` can bring it back.
    #
    # The voice keeps its position: when the listeners move, the mixer
    # re-places it. Move the source itself with `#place`.
    def play_at(sound : Sound, position : Position | Garnet::Math::Vec3, channel : Channel = Channel::Effects, *,
                range : Number = 18.0, gain raw_gain : Number = 1_f32, pitch raw_pitch : Number = 1_f32,
                delay : Time::Span | Number = 0, voice_limit : Int32? = nil, loop : Bool = false, falloff : Falloff = Falloff.new, priority : Int32? = nil) : Cue
      gain, pitch, range, position = raw_gain.to_f32, raw_pitch.to_f32, range.to_f64, Position.from(position)
      check_gain(gain)
      check_pitch(pitch)
      check_place(position, range)
      raise ArgumentError.new("Audio voice limit must be positive") if voice_limit && voice_limit < 1
      cue = next_cue
      @pending << Op::PlayAt.new(cue, sound, channel, position, range, gain, pitch, seconds(delay), voice_limit || Int32::MAX, loop, falloff, priority)
      cue
    end

    # Moves a cue started with `#play_at` to *position*, with a new *range*
    # and *gain*. Omit *falloff* to retain the current distance profile.
    def place(cue : Cue, position : Position | Garnet::Math::Vec3, *, range : Number = 18.0, gain raw_gain : Number = 1_f32, falloff : Falloff? = nil) : Nil
      gain, range, position = raw_gain.to_f32, range.to_f64, Position.from(position)
      check_gain(gain)
      check_place(position, range)
      @pending << Op::Place.new(cue, position, range, gain, falloff)
    end

    # Replaces the listeners `#play_at` cues are placed for. Several
    # listeners (split screen) mix by the loudest level. Without listeners,
    # placed cues are inaudible.
    #
    # Configured acoustics also update when the listener mix changes.
    def listeners=(listeners : Enumerable(Listener)) : Nil
      @pending << Op::Listeners.new(listeners.size)
      listeners.each { |listener| @pending << Op::ListenerAt.new(listener) }
      @zones.try &.update(listeners) { |snapshot, tween| apply_snapshot(snapshot, tween) }
    end

    # Streams the file at *path* on *channel* (music by default). See `Mixer#play_stream`.
    def stream(path : Path | String, channel : Channel = Channel::Music, *, gain raw_gain : Number = 1_f32,
               pan raw_pan : Number = 0_f32, loop : Bool = false, region : StreamRegion? = nil, pitch raw_pitch : Number = 1_f32) : Cue
      gain, pan = raw_gain.to_f32, raw_pan.to_f32
      pitch = raw_pitch.to_f32
      check_pitch(pitch)
      check_gain(gain)
      check_pan(pan)
      cue = next_cue
      @pending << Op::Stream.new(cue, path.to_s, channel, gain, pan, loop, region, pitch)
      cue
    end

    # Instantiate a private source before transferring it to the mixer.
    def play_patch(patch : SoundPatch, clips : Hash(String, Sound) = {} of String => Sound,
                   *, parameters : Hash(String, Float64) = {} of String => Float64,
                   streams : Hash(String, MusicStream) = {} of String => MusicStream,
                   preset : (String | PatchPreset)? = nil) : Cue
      plan = preset.is_a?(String) ? patch.preset(preset, @sample_rate) : preset
      raise ArgumentError.new("Patch preset sample rate mismatch") if plan && plan.sample_rate != @sample_rate
      source = PatchSource.new(patch, clips, streams: streams, preset: plan)
      parameters.each { |name, value| source.parameter(name, value) }
      cue = next_cue
      send(&.patch_cue(cue, source))
      cue
    end

    def patch_parameter(cue : Cue, name : String, value : Number, frames : Int32 = 0) : Nil
      send(&.patch_parameter(cue, name, value.to_f64, frames))
    end

    # The frame is relative to this voice. Omit it for the next rendered sample.
    def patch_trigger(cue : Cue, name : String, *, at_frame : Int64? = nil) : Nil
      send(&.patch_trigger(cue, name, at_frame))
    end

    # Start the stems as one cue. Copy the editable state and source tables
    # before the mixer thread can observe them. Playlist sections are separate.
    def play_music(music : AdaptiveMusic, sounds : Hash(String, Sound) = {} of String => Sound, *,
                   streams : Hash(String, MusicStream) = {} of String => MusicStream,
                   state : String = music.initial_state) : Cue
      states = music.states.transform_values { |item| item.copy_with(stem_gains: item.stem_gains.dup) }
      song = AdaptiveMusic.new(music.bpm, music.beats_per_bar, music.bus, music.stems.dup, states, state, music.transitions.dup)
      names = song.stems.map(&.sound).to_set
      song.transitions.each { |rule| rule.accent.try { |name| names << name } }
      clips = sounds.select { |name, _| names.includes?(name) }
      files = streams.select { |name, _| names.includes?(name) }
      cue = next_cue
      send(&.music_cue(cue, song, clips, files))
      cue
    end

    # Schedule a state change against the audible state on the mixer clock.
    def transition_music(cue : Cue, state : String, *, quantize_bars : Int32? = nil,
                         crossfade_beats : Float64? = nil, accent_stream : MusicStream? = nil) : Nil
      send(&.transition_music(cue, state, quantize_bars, crossfade_beats, accent_stream))
    end

    # Starts the group's saved timing as one cue. Detach the group and
    # its sound lookup before handing them to the mixer owner.
    def play_pattern(bank : SfxBank, sounds : Hash(String, Sound), group_name : String,
                     *, parameters : Hash(String, String) = {} of String => String, intensity : Float64 = 0.0,
                     streams : Hash(String, MusicStream) = {} of String => MusicStream) : Cue
      BankPattern.check_intensity(intensity)
      group = bank.groups[group_name]? || raise ArgumentError.new("Unknown SFX group #{group_name}")
      raise ArgumentError.new("No pattern saved for #{group_name}") unless group.pattern
      copy = SfxBank.new({group_name => group.copy_with(entries: group.entries.dup, switch_cases: group.switch_cases.dup)})
      clips = {} of String => Sound
      files = {} of String => MusicStream
      group.entries.each do |entry|
        name = entry.sound
        if sound = sounds[name]?
          raise ArgumentError.new("Multiple sources for #{name}") if streams.has_key?(name)
          clips[name] = sound
        else
          files[name] = streams.fetch(name) { raise ArgumentError.new("Missing sound #{name}") }
        end
      end
      values = parameters.dup
      cue = next_cue
      send { |engine| engine.pattern_cue(cue, copy, clips, group_name, values, intensity, files) }
      cue
    end

    # Retime this cue without restarting it or affecting existing voices.
    def pattern_intensity(cue : Cue, value : Number) : Nil
      amount = value.to_f64
      BankPattern.check_intensity(amount)
      send(&.pattern_intensity(cue, amount))
    end

    # Update a switch for subsequent triggers without restarting the clock.
    def pattern_parameter(cue : Cue, name : String, value : String) : Nil
      send(&.pattern_parameter(cue, name, value))
    end

    # Stops *cue* if it is still playing. Emits `CueFinished` with `Stopped`.
    def stop(cue : Cue) : Nil
      @pending << Op::Stop.new(cue)
    end

    # Changes the gain of a playing cue.
    def gain(cue : Cue, gain raw_gain : Number) : Nil
      gain = raw_gain.to_f32
      check_gain(gain)
      @pending << Op::Gain.new(cue, gain)
    end

    # Changes the pan of a playing cue.
    def pan(cue : Cue, pan raw_pan : Number) : Nil
      pan = raw_pan.to_f32
      check_pan(pan)
      @pending << Op::Pan.new(cue, pan)
    end

    # Changes the pitch of a playing clip or stream.
    def pitch(cue : Cue, pitch raw_pitch : Number) : Nil
      pitch = raw_pitch.to_f32
      check_pitch(pitch)
      @pending << Op::Pitch.new(cue, pitch)
    end

    # Sets per-voice occlusion (`0.0` clear .. `1.0` muffled) of a playing cue.
    def occlusion(cue : Cue, amount : Number) : Nil
      occ = amount.to_f32
      raise ArgumentError.new("Audio occlusion must be within [0, 1]") unless (0_f32..1_f32).includes?(occ)
      @pending << Op::Occlusion.new(cue, occ)
    end

    # Sets the gain of *channel* (optionally ramped over *tween*).
    def volume(channel : Channel, gain raw_gain : Number, tween : Tween = Tween.instant) : Nil
      gain = raw_gain.to_f32
      check_gain(gain)
      @pending << Op::Volume.new(channel, gain, tween)
    end

    # Apply channel levels and configured sends and insert controls together.
    def apply_snapshot(snapshot : MixerSnapshot, tween : Tween = Tween.instant) : Nil
      snapshot.bus_gains.each_value { |gain| check_gain(gain) }
      if mix = @mix
        mix.validate_controls(snapshot)
        state = snapshot.detached
        send(&.apply_mix(state, tween))
      elsif !snapshot.sends.empty? || !snapshot.inserts.empty?
        raise ArgumentError.new("Snapshot controls require a mixer asset")
      else
        snapshot.bus_gains.each do |name, target|
          channel = name == "sfx" ? Channel::Effects : Channel.parse?(name)
          volume(channel, target, snapshot.tween_for(name, tween)) if channel
        end
      end
    end

    # Sets a game parameter using the ramp duration saved in the mixer.
    def mix_parameter(name : String, value : Number) : Nil
      config = @mix || raise ArgumentError.new("No mixer asset configured")
      apply_snapshot(config.parameter_snapshot(name, value), config.parameters[name].tween)
    end

    def blend_snapshots(weights : Hash(String, Float64), tween : Tween = Tween.linear(0.25)) : Nil
      config = @mix || raise ArgumentError.new("No mixer asset configured")
      apply_snapshot(config.blend(weights), tween)
    end

    # Starts, pauses, stops, or retimes a musical `ClockHandle` on the mixer thread.
    def start_clock(clock : ClockHandle) : Nil
      @pending << Op::ClockStart.new(clock)
    end

    # :ditto:
    def pause_clock(clock : ClockHandle) : Nil
      @pending << Op::ClockPause.new(clock)
    end

    # :ditto:
    def stop_clock(clock : ClockHandle) : Nil
      @pending << Op::ClockStop.new(clock)
    end

    # :ditto:
    def set_clock_speed(clock : ClockHandle, speed : ClockSpeed, tween : Tween = Tween.instant) : Nil
      @pending << Op::ClockSetSpeed.new(clock, speed, tween)
    end

    # Tweens a `TweenerModulator` handle on the mixer thread.
    def set_modulator(mod : ModulatorHandle, value : Number, tween : Tween = Tween.instant) : Nil
      val = value.to_f64
      raise ArgumentError.new("Modulator target must be finite") unless val.finite?
      @pending << Op::ModulatorSet.new(mod, val, tween)
    end

    # Returns the latest stereo peak/RMS meter for *channel*.
    def meter(channel : Channel) : BusMeter
      @channel_meters[channel.value]
    end

    # Runs *block* with the mixer thread's `Engine`, for operations this
    # interface doesn't cover. The block must not touch the world.
    #
    # The engine reaches the channel buses (`engine.bus(Channel::Effects)`),
    # the `SpatialMixer` and the `Mixer`, and forwards other `Mixer` methods,
    # so `send { |mixer| mixer.gain(voice, 0.5) }` keeps working.
    def send(&block : Engine ->) : Nil
      @pending << Op::Send.new(block)
    end

    # :nodoc:
    def take(into : Array(Command)) : Nil
      into.concat(@pending)
      @pending.clear
    end

    # :nodoc:
    def report(@stats : PlaybackStats?, @sample_clock : UInt64, @device_running : Bool,
               @channel_meters : ChannelMeters = ChannelMeters.new(BusMeter.new)) : Nil
    end

    private def next_cue : Cue
      @next_cue += 1
      Cue.new(@next_cue)
    end

    private def check_gain(gain : Float32) : Nil
      raise ArgumentError.new("Audio gain must be within [0, 1]") unless (0_f32..1_f32).includes?(gain)
    end

    private def check_pan(pan : Float32) : Nil
      raise ArgumentError.new("Audio pan must be within [-1, 1]") unless (-1_f32..1_f32).includes?(pan)
    end

    private def check_pitch(pitch : Float32) : Nil
      raise ArgumentError.new("Audio pitch must be positive and finite") unless pitch.finite? && pitch > 0
    end

    private def check_place(position : Position, range : Float64) : Nil
      raise ArgumentError.new("Expected a finite position and positive range") unless position.finite? && range.finite? && range > 0
    end

    private def seconds(delay : Time::Span | Number) : Float64
      seconds = delay.is_a?(Time::Span) ? delay.total_seconds : delay.to_f64
      raise ArgumentError.new("Audio delay must be finite and nonnegative") unless seconds.finite? && seconds >= 0
      seconds
    end
  end

  # Mixer-thread state: the `Mixer`, its channel buses, the `SpatialMixer`
  # that places `Output#play_at` cues, and the cue map.
  #
  # Only the thread that created it may use it. `Output#send` blocks
  # receive it; methods it doesn't define go to the `Mixer`.
  class Engine
    private record Placement, position : Position, range : Float64, gain : Float32, falloff : Falloff

    # The mixer, owned by the mixer thread.
    getter mixer : Mixer
    # Places `Output#play_at` cues for the listeners from `Output#listeners=`.
    getter spatial : SpatialMixer
    @buses = {} of Channel => Bus
    @voices = {} of UInt64 => Voice
    @cues = {} of Voice => Cue
    @patches = {} of Cue => PatchSource
    @songs = {} of Cue => AdaptiveMusicPlayer
    @music_owners = {} of Voice => Cue
    @active_patterns = {} of Cue => BankPlayback
    @placements = {} of UInt64 => Placement
    @finished = [] of CueFinished | OutputError
    # Listeners arriving through `Op::Listeners` and `Op::ListenerAt`.
    @incoming = [] of Listener
    @expected = 0

    forward_missing_to @mixer

    @routes = {} of String => Bus

    def initialize(sample_rate : Int32, config : MixerConfig? = nil)
      @mixer = Mixer.new(sample_rate)
      @spatial = SpatialMixer.new(@mixer)
      @routes = config.apply_to(@mixer) if config
      @routes["master"] = @mixer.master
      Channel.each do |channel|
        key = channel.to_s.underscore
        route = @routes[key]?
        route ||= @routes["sfx"]? if channel.effects?
        @buses[channel] = route || @mixer.bus
      end
    end

    # Resolve a bank against authored routes, falling back to the same
    # built-in channels used by Output#play.
    def bank_player(bank : SfxBank, sounds : Hash(String, Sound), *, seed : Int64? = nil,
                    streams : Hash(String, MusicStream) = {} of String => MusicStream) : SfxBankPlayer
      routes = @routes.dup
      @buses.each { |channel, target| routes[channel.to_s.underscore] ||= target }
      routes["sfx"] ||= bus(Channel::Effects)
      SfxBankPlayer.new(bank, sounds, @mixer, routes, seed: seed, streams: streams)
    end

    def bus(name : String) : Bus
      @routes[name]? || raise ArgumentError.new("Unknown mixer bus #{name}")
    end

    # :nodoc:
    def apply_mix(snapshot, tween)
      snapshot.bus_gains.each do |name, gain|
        channel = name == "sfx" ? Channel::Effects : Channel.parse?(name)
        target = @routes[name]? || (bus(channel) if channel)
        @mixer.set_bus_gain(target, gain, snapshot.tween_for(name, tween)) if target
      end
      @mixer.apply_controls(snapshot, @routes, tween)
    end

    # Returns the bus for *channel*.
    def bus(channel : Channel) : Bus
      @buses[channel]
    end

    # Creates a bus, like `Mixer#bus`.
    def bus(parent : Bus = @mixer.master, gain : Number = 1_f32) : Bus
      @mixer.bus(parent, gain)
    end

    # Returns the live voice for *cue*, or `nil` once it has finished.
    def voice(cue : Cue) : Voice?
      active = @voices[cue.id]?
      active if active && @mixer.active?(active)
    end

    # Returns the current listeners.
    def listeners : Array(Listener)
      @spatial.listeners
    end

    # :nodoc:
    def play_cue(cue : Cue, sound : Sound, channel : Channel, gain : Float32, pitch : Float32, pan : Float32,
                 loop_frames : Tuple(Int32, Int32)?, delay : Float64 = 0.0, priority : Int32? = nil) : Nil
      track(cue) { @mixer.play(sound, bus(channel), gain, pitch, pan, at: start(delay), loop_frames: loop_frames, priority: priority) }
    end

    # :nodoc:
    def stream_cue(cue : Cue, path : String, channel : Channel, gain : Float32, pan : Float32, loop : Bool, region : StreamRegion?, pitch : Float32 = 1_f32) : Nil
      track(cue) { @mixer.play_stream(path, bus(channel), gain, pan, loop: loop, region: region, pitch: pitch) }
    end

    private def asset_bus(name)
      channel = name == "sfx" ? Channel::Effects : Channel.parse?(name)
      @routes[name]? || (channel ? bus(channel) : @mixer.master)
    end

    # :nodoc:
    def patch_cue(cue, source) : Nil
      track(cue) do
        voice = @mixer.play_source(source, bus: asset_bus(source.patch.bus))
        @patches[cue] = source
        voice
      end
    end

    # :nodoc:
    def patch_parameter(cue, name, value, frames) : Nil
      @patches[cue]?.try(&.parameter(name, value, frames))
    end

    # :nodoc:
    def patch_trigger(cue, name, at_frame) : Nil
      @patches[cue]?.try(&.trigger(name, at_frame: at_frame))
    end

    # :nodoc:
    def music_cue(cue, song, clips, files) : Nil
      route = asset_bus(song.bus)
      player = AdaptiveMusicPlayer.new(song, clips, @mixer, route, streams: files)
      player.start
      player.voices.each_value { |voice| @music_owners[voice] = cue }
      @songs[cue] = player
    rescue ex
      @finished << CueFinished.new(cue, :failed, ex.message || ex.class.name)
    end

    # :nodoc:
    def transition_music(cue, state, bars, beats, stream) : Nil
      player = @songs[cue]? || return
      prior = player.accent_voice if player.pending?
      prior = nil if prior && !@mixer.active?(prior)
      player.transition_to(state, quantize_bars: bars, crossfade_beats: beats, accent_stream: stream)
      @music_owners.delete(prior) if prior
      if voice = player.accent_voice
        @music_owners[voice] = cue
      end
    end

    private def stop_music(cue)
      @songs.delete(cue).try(&.stop)
      @music_owners.reject! { |_, owner| owner == cue }
    end

    # A stem should never end on its own. A failed one-shot, on the other
    # hand, leaves the looping transport usable.
    private def music_completion(cue, completion, into)
      player = @songs[cue]? || return
      if player.voices.has_value?(completion.voice)
        stop_music(cue)
        into << CueFinished.new(cue, :failed, completion.error || "Music stem ended unexpectedly")
      elsif error = completion.error
        into << OutputError.new("Music cue #{cue.id} accent failed: #{error}")
      end
    end

    # :nodoc:
    def pattern_cue(cue, bank, clips, group, parameters, intensity, streams) : Nil
      @active_patterns[cue] = bank_player(bank, clips, streams: streams).start_pattern(group, parameters: parameters, intensity: intensity)
    rescue ex
      @finished << CueFinished.new(cue, :failed, ex.message || ex.class.name)
    end

    # :nodoc:
    def pattern_intensity(cue, value) : Nil
      @active_patterns[cue]?.try(&.intensity=(value))
    end

    # :nodoc:
    def pattern_parameter(cue, name, value) : Nil
      if run = @active_patterns[cue]?
        run.parameters[name] = value
      end
    end

    private def finish_pattern(cue, run)
      if run.playing?
        run.stop
        @finished << CueFinished.new(cue, :stopped)
      elsif error = run.error
        @finished << CueFinished.new(cue, :failed, error)
      else
        @finished << CueFinished.new(cue, run.skipped == run.attempts ? CompletionKind::Skipped : CompletionKind::Finished)
      end
    end

    private def stop_cue(cue)
      if @songs.has_key?(cue)
        stop_music(cue)
        @finished << CueFinished.new(cue, :stopped)
      elsif run = @active_patterns.delete(cue)
        finish_pattern(cue, run)
      elsif active = voice(cue)
        @mixer.stop(active)
      end
    end

    # Applies one `Output` command. A failure becomes an `OutputError` (or a
    # failed `CueFinished`) returned by the next `#drain`.
    def apply(command : Output::Command) : Nil
      case command
      in Output::Op::Play
        play_cue(command.cue, command.sound, command.channel, command.gain, command.pitch, command.pan, command.loop_frames, command.delay, command.priority)
      in Output::Op::PlayAt     then play_at(command)
      in Output::Op::Place      then place(command)
      in Output::Op::Listeners  then expect_listeners(command.count)
      in Output::Op::ListenerAt then add_listener(command.listener)
      in Output::Op::Stream
        stream_cue(command.cue, command.path, command.channel, command.gain, command.pan, command.looping, command.region, command.pitch)
      in Output::Op::Stop          then stop_cue(command.cue)
      in Output::Op::Gain          then voice(command.cue).try { |voice| @mixer.gain(voice, command.gain) }
      in Output::Op::Pan           then voice(command.cue).try { |voice| @mixer.pan(voice, command.pan) }
      in Output::Op::Pitch         then voice(command.cue).try { |voice| @mixer.pitch(voice, command.pitch) }
      in Output::Op::Occlusion     then voice(command.cue).try { |voice| @mixer.occlusion(voice, command.amount) }
      in Output::Op::Volume        then @mixer.set_bus_gain(bus(command.channel), command.gain, command.tween)
      in Output::Op::ClockStart    then @mixer.clock_start(command.clock)
      in Output::Op::ClockPause    then @mixer.clock_pause(command.clock)
      in Output::Op::ClockStop     then @mixer.clock_stop(command.clock)
      in Output::Op::ClockSetSpeed then @mixer.clock_set_speed(command.clock, command.speed, command.tween)
      in Output::Op::ModulatorSet  then @mixer.set_modulator_value(command.mod, command.value, command.tween)
      in Output::Op::Send          then command.block.call(self)
      end
    rescue ex
      @finished << OutputError.new(ex.message || ex.class.name)
    end

    # Snapshots stereo peak/RMS meters for all built-in `Channel` buses.
    def snapshot_meters : ChannelMeters
      meters = ChannelMeters.new(BusMeter.new)
      Channel.each { |channel| meters[channel.value] = @mixer.meter(bus(channel)) }
      meters
    end

    # :nodoc:
    def run(commands : Array(Output::Command)) : Nil
      commands.each { |command| apply(command) }
      commands.clear
    end

    # :nodoc:
    # Moves completions and errors into *into*, freeing voice capacity.
    def drain(into : Array(CueFinished | OutputError)) : Nil
      @active_patterns.reject! do |cue, run|
        next false if run.playing?
        finish_pattern(cue, run)
        true
      end
      into.concat(@finished)
      @finished.clear
      @mixer.drain_events do |completion|
        if owner = @music_owners.delete(completion.voice)
          music_completion(owner, completion, into)
        elsif cue = @cues.delete(completion.voice)
          @patches.delete(cue)
          @playlists.delete(cue)
          @voices.delete(cue.id)
          @placements.delete(cue.id)
          event = CueFinished.new(cue, completion.kind, completion.error)
          {% if flag?(:garnet_profile) %}
            event.profile_voice = completion.voice
          {% end %}
          into << event
        end
      end
    end

    # :nodoc:
    def close : Nil
      @patches.clear
      @playlists.clear
      @songs.clear
      @music_owners.clear
      @active_patterns.clear
      @mixer.close
    end

    private def play_at(command : Output::Op::PlayAt) : Nil
      cue = command.cue
      level, pan = @spatial.mix_at(command.position, command.range, command.falloff)
      if (level.zero? && !command.looping) || @mixer.voice_count >= command.voice_limit || !@mixer.voice_available?
        @finished << CueFinished.new(cue, :skipped)
        return
      end
      loop_frames = command.looping ? {0, command.sound.frames} : nil
      track(cue) do
        @mixer.play(command.sound, bus(command.channel), command.gain * level, command.pitch, pan,
          at: start(command.delay), loop_frames: loop_frames, priority: command.priority)
      end
      @placements[cue.id] = Placement.new(command.position, command.range, command.gain, command.falloff) if @voices.has_key?(cue.id)
    end

    private def place(command : Output::Op::Place) : Nil
      cue = command.cue
      voice = voice(cue) || return
      profile = command.falloff || @placements[cue.id]?.try(&.falloff) || Falloff.new
      placement = Placement.new(command.position, command.range, command.gain, profile)
      @placements[cue.id] = placement
      apply_placement(voice, placement)
    end

    private def apply_placement(voice : Voice, placement : Placement) : Nil
      level, pan = @spatial.mix_at(placement.position, placement.range, placement.falloff)
      @mixer.gain(voice, placement.gain * level)
      @mixer.pan(voice, pan)
    end

    private def expect_listeners(count : Int32) : Nil
      @incoming.clear
      @expected = count
      commit_listeners if count == 0
    end

    private def add_listener(listener : Listener) : Nil
      @incoming << listener
      commit_listeners if @incoming.size == @expected
    end

    # Installs the received listeners and re-places every placed voice if
    # they changed.
    private def commit_listeners : Nil
      return if @incoming == @spatial.listeners
      @spatial.listeners = @incoming
      @placements.each do |id, placement|
        if voice = @voices[id]?
          apply_placement(voice, placement)
        end
      end
    end

    private def start(delay : Float64) : UInt64
      @mixer.sample_clock + (delay * @mixer.sample_rate).round.to_u64
    end

    private def track(cue : Cue, &) : Nil
      voice = yield
      @voices[cue.id] = voice
      @cues[voice] = cue
    rescue ex
      @finished << CueFinished.new(cue, :failed, ex.message)
    end
  end

  # A device-less `Output` for tests and offline rendering: commands run
  # and samples render only when `#render` is called, on the calling thread.
  #
  # ```
  # headless = Garnet::Audio::Headless.new
  # headless.output.play(chime)
  # samples = headless.render(480) # 480 stereo frames, interleaved L/R
  # headless.events                # => [CueFinished] once the chime ends
  # ```
  #
  # `Audio::Plugin.new(device: false)` mixes through one of these; reach it
  # with `Plugin#headless` to inspect what each `Audio` phase rendered.
  class Headless
    # The command interface; queue commands on it, then `#render`.
    getter output : Output
    # The mixer-side state, for inspection.
    getter engine : Engine
    # When true, `#render` appends every block to `#recorded`.
    property? recording = false
    # Every sample rendered while `#recording?`, interleaved stereo.
    getter recorded = [] of Float32
    @commands = [] of Output::Command
    @events = [] of CueFinished | OutputError
    @block = Slice(Float32).new(0)
    @size = 0

    def initialize(@output : Output = Output.new)
      @engine = Engine.new(@output.sample_rate, @output.mixer_config)
    end

    # Runs the commands queued on `#output`, renders *frames* stereo frames
    # and returns them (interleaved, valid until the next render).
    def render(frames : Int32) : Slice(Float32)
      @output.take(@commands)
      advance(@commands, frames)
    end

    # Renders *duration* of audio, rounded to whole frames.
    def render(duration : Time::Span) : Slice(Float32)
      render((duration.total_seconds * @output.sample_rate).round.to_i)
    end

    # The block the last render returned.
    def last : Slice(Float32)
      @block[0, @size]
    end

    # Returns and clears the completions and errors since the last call.
    def events : Array(CueFinished | OutputError)
      @engine.drain(@events)
      events = @events.dup
      @events.clear
      events
    end

    # :nodoc:
    def advance(commands : Array(Output::Command), frames : Int32) : Slice(Float32)
      raise ArgumentError.new("Cannot render a negative number of frames") if frames < 0
      @engine.run(commands)
      @block = Slice(Float32).new(frames * 2) if @block.size < frames * 2
      @size = frames * 2
      block = @block[0, @size]
      @engine.mixer.render(block) if frames > 0
      @recorded.concat(block) if @recording
      @output.report_playlists(@engine)
      @output.report(nil, @engine.mixer.sample_clock, false, @engine.snapshot_meters)
      block
    end

    # :nodoc:
    def drain(into : Array(CueFinished | OutputError)) : Nil
      into.concat(@events)
      @events.clear
      @engine.drain(into)
    end

    # Releases the mixer's decoders.
    def close : Nil
      @engine.close
      @output.report_playlists
    end
  end

  # Installs engine-managed audio: an `Output` resource for gameplay and a
  # mixer that is pumped independently of the frame loop.
  #
  # ## Threads
  #
  # - World thread: systems call `Output` methods, which only record plain
  #   command values. The `audio.output` system (`Audio` phase) pushes the
  #   frame's commands onto a lock-free `Garnet::CommandQueue` for the mixer
  #   thread and drains a second one carrying `CueFinished` and `OutputError`
  #   events back. Neither direction allocates per command in steady state.
  #   A burst larger than the queue (1024 commands within one mixer tick)
  #   carries over to the next frame, still in order.
  # - Mixer thread (`device: true`, the default): a dedicated thread creates
  #   and exclusively owns the `Mixer` and the `Device`. It runs commands,
  #   keeps the device queue *latency* deep, renders, drains completions and
  #   starts or stops the device. A slow or paused frame never starves the
  #   device; only a stall longer than *latency* on the mixer thread can.
  #   Every tick, and once more on shutdown, it also runs the native releases
  #   that GC finalizers deferred to it (`Garnet::ReleaseQueue.drain_current`).
  # - Host events arrive through `Lifecycle#subscribe` as soon as the driver
  #   sees them: `Suspend` and `AudioInterrupted` stop the device,
  #   `Resume` and `AudioRestored` restart it, `Close` shuts the thread down.
  #
  # With `device: false` (or `GARNET_AUDIO=off`), the mixer lives on the world
  # thread and renders exactly one frame's worth of samples in the `Audio`
  # phase, so headless tests and captures are deterministic. If the device
  # cannot open, the mixer thread keeps the clock running in real time and
  # emits an `OutputError`.
  class Plugin
    include Garnet::Plugin

    # Resource for gameplay.
    getter output : Output
    @device : Bool
    @backend : Backend? = nil
    @commands = [] of Output::Command
    @events = [] of CueFinished | OutputError

    # *latency* is the device queue depth the mixer thread maintains, and
    # *period* how often it wakes to refill.
    def initialize(*, device : Bool? = nil, @sample_rate : Int32 = SAMPLE_RATE,
                   @latency : Time::Span = 64.milliseconds, @period : Time::Span = 5.milliseconds,
                   mixer_config : MixerConfig? = nil)
      Audio.check_rate(@sample_rate)
      @device = device.nil? ? ENV["GARNET_AUDIO"]? != "off" : device
      @output = Output.new(@sample_rate, mixer_config: mixer_config)
    end

    # Reports whether a mixer thread with a hardware device was requested.
    def device? : Bool
      @device
    end

    # The world-thread mixer of a `device: false` plugin, once built: use
    # it in tests to inspect rendered samples (`Headless#last`,
    # `Headless#recording=`). `nil` with a device.
    def headless : Headless?
      @backend.as?(Inline).try &.headless
    end

    # Switches this plugin to deterministic world-thread mixing (closing any
    # hardware device thread) and returns its `Headless` mixer, if built.
    # Safe to call before or after `#build`, so offline video capture works
    # regardless of plugin registration order.
    def use_headless! : Headless?
      if existing = headless
        return existing
      end
      @device = false
      if backend = @backend
        suspended = backend.suspended?
        interrupted = backend.interrupted?
        backend.close
        @output.report_playlists
        {% if flag?(:garnet_profile) %}
          @output.reset_profile_owners
        {% end %}
        inline = Inline.new(@output)
        inline.sync_state(suspended, interrupted)
        @backend = inline
        inline.headless
      else
        nil
      end
    end

    def build(world : World) : Nil
      world.add_resource(@output)
      @device = false if world.resource?(OfflineCapture)
      @backend = @device ? Threaded.new(@sample_rate, @latency, @period, @output.mixer_config) : Inline.new(@output)
      world.resource(Lifecycle) { Lifecycle.new }.subscribe(world) { |event| @backend.try &.host(event) }
      world.schedule.add(:audio, name: "audio.output") do |w, seconds|
        backend = @backend || next
        @output.take(@commands)
        backend.submit(@commands, seconds)
        backend.collect(@events, @output)
        @events.each do |event|
          case event
          in CueFinished then w.emit(event)
          in OutputError then w.emit(event)
          end
        end
        {% if flag?(:garnet_profile) %}
          recorder = w.resource?(Profile::Recorder)
          backend.record_profile(recorder, @events, @commands.size, @sample_rate)
          @output.record_voices(recorder, backend.readings, @events)
        {% end %}
        @events.clear
        @output.report(backend.stats, backend.sample_clock, backend.device_running?, backend.channel_meters)
      end
    end

    def close(world : World) : Nil
      @backend.try &.close
      @output.report_playlists
      @backend = nil
      world.remove_resource(Output) if world.resource?(Output).same?(@output)
    end

    # :nodoc:
    abstract class Backend
      getter stats : PlaybackStats? = nil
      getter sample_clock = 0_u64
      getter? device_running = false
      getter channel_meters : ChannelMeters = ChannelMeters.new(BusMeter.new)
      @suspended = false
      @interrupted = false

      {% if flag?(:garnet_profile) %}
        getter readings = Array(VoiceReading).new(Mixer::DEFAULT_MAX_VOICES)
        @profile = Mixer::ProfileSnapshot.new
        @previous = Mixer::ProfileSnapshot.new
        @previous_clock = 0_u64
        @previous_underruns = 0_u64

        # Only the world thread touches the recorder. Track the baseline
        # even between sessions, including when the backend is replaced.
        def record_profile(recorder : Profile::Recorder?, events, deferred : Int32, rate : Int32) : Nil
          previous, @previous = @previous, @profile
          clock, @previous_clock = @previous_clock, @sample_clock
          underruns, @previous_underruns = @previous_underruns, @stats.try(&.underrun_frames) || 0_u64
          return unless recorder && !recorder.closed?
          recorder.count("audio.voices", @profile.voices.to_f64)
          recorder.count("audio.virtual_clips", @profile.virtual_clips.to_f64)
          recorder.count("audio.scheduled", @profile.scheduled.to_f64)
          recorder.count("audio.streams", @profile.streams.to_f64)
          recorder.count("audio.sources", @profile.sources.to_f64)
          recorder.count("audio.clip_bytes", @profile.clip_bytes.to_f64)
          recorder.count("audio.stream_buffer_bytes", @profile.stream_buffer_bytes.to_f64)
          elapsed = @profile.render_time - previous.render_time
          frames = @sample_clock - clock
          recorder.count("audio.render_ms", elapsed.total_milliseconds)
          recorder.count("audio.render_frames", frames.to_f64)
          if frames > 0
            recorder.count("audio.render_load_pct", elapsed.total_seconds * rate * 100 / frames)
            record_peak(recorder, "audio.master_peak", Channel::Master)
            record_peak(recorder, "audio.music_peak", Channel::Music)
            record_peak(recorder, "audio.effects_peak", Channel::Effects)
            record_peak(recorder, "audio.ambience_peak", Channel::Ambience)
            record_peak(recorder, "audio.dialogue_peak", Channel::Dialogue)
          end
          recorder.count("audio.stream_read_ms", (@profile.read_time - previous.read_time).total_milliseconds)
          recorder.count("audio.stream_read_frames", (@profile.read_frames - previous.read_frames).to_f64)
          recorder.count("audio.deferred_commands", deferred.to_f64)
          recorder.count("audio.skipped", events.count { |event| event.is_a?(CueFinished) && event.kind.skipped? }.to_f64)
          recorder.count("audio.errors", events.count { |event| event.is_a?(OutputError) || event.kind.failed? }.to_f64)
          if @stats
            recorder.count("audio.underrun_frames", (@previous_underruns - underruns).to_f64)
          end
        end

        private def record_peak(recorder, name, channel)
          meter = @channel_meters[channel.value]
          recorder.count(name, {meter.peak_left, meter.peak_right}.max.to_f64)
        end
      {% end %}

      def host(event : HostEvent) : Nil
        return close if event.close?
        update do
          case event
          when .suspend?           then @suspended = true
          when .resume?            then @suspended = false
          when .audio_interrupted? then @interrupted = true
          when .audio_restored?    then @interrupted = false
          end
        end
      end

      def running? : Bool
        !@suspended && !@interrupted
      end

      def suspended? : Bool
        @suspended
      end

      def interrupted? : Bool
        @interrupted
      end

      def sync_state(suspended : Bool, interrupted : Bool) : Nil
        update do
          @suspended = suspended
          @interrupted = interrupted
        end
      end

      abstract def submit(commands : Array(Output::Command), seconds : Float32) : Nil
      abstract def collect(into : Array(CueFinished | OutputError), output : Output) : Nil
      abstract def close : Nil

      protected def update(&) : Nil
        yield
      end
    end

    # Mixes on the world thread, one frame of samples per `Audio` phase.
    private class Inline < Backend
      getter headless : Headless?
      @remainder = 0_f64

      def initialize(output : Output)
        @sample_rate = output.sample_rate
        @headless = Headless.new(output)
      end

      def submit(commands : Array(Output::Command), seconds : Float32) : Nil
        headless = @headless || return commands.clear
        frames = 0
        if running?
          @remainder += seconds.to_f64 * @sample_rate
          frames = (@remainder + 1e-3).floor.to_i # absorb Float32 delta rounding
          @remainder -= frames
        end
        headless.advance(commands, {frames, 0}.max)
        {% if flag?(:garnet_profile) %}
          @profile = headless.engine.mixer.profile_snapshot
          headless.engine.capture_voices(@readings)
        {% end %}
        @sample_clock = headless.engine.mixer.sample_clock
        @channel_meters = headless.engine.snapshot_meters
      end

      def collect(into : Array(CueFinished | OutputError), output : Output) : Nil
        @headless.try &.drain(into)
      end

      def close : Nil
        @headless.try &.close
        @headless = nil
      end
    end

    # Mixes and pumps the device on a dedicated thread.
    #
    # Commands and completions cross threads through two lock-free SPSC
    # `Garnet::CommandQueue`s: the World thread is the only producer of
    # `@commands` and the mixer thread the only producer of `@completions`.
    # `@lock` guards only the wake-up, host state and statistics, never the
    # data path, and nothing allocates while holding it.
    private class Threaded < Backend
      COMMAND_CAPACITY    = 1024
      COMPLETION_CAPACITY =  512

      @lock = Thread::Mutex.new
      @wake = Thread::ConditionVariable.new
      @commands = CommandQueue(Output::Command).new(COMMAND_CAPACITY)
      @completions = CommandQueue(CueFinished | OutputError).new(COMPLETION_CAPACITY)
      @closed = false
      # Set by the mixer thread when it exits, so later commands are dropped.
      @stopped = Atomic(Bool).new(false)
      # Completions `@completions` had no room for; mixer thread only.
      @overflow = [] of CueFinished | OutputError
      @thread : Garnet::OwnerThread?
      @shared_stats : PlaybackStats? = nil
      {% if flag?(:garnet_profile) %}
        @shared_profile = Mixer::ProfileSnapshot.new
        @shared_readings = Array(VoiceReading).new(Mixer::DEFAULT_MAX_VOICES)
        @worker_readings = Array(VoiceReading).new(Mixer::DEFAULT_MAX_VOICES)
      {% end %}
      @shared_playlists = Array(PlaylistStatus).new(Mixer::DEFAULT_MAX_VOICES)
      @worker_playlists = Array(PlaylistStatus).new(Mixer::DEFAULT_MAX_VOICES)
      @shared_clock = 0_u64
      @shared_running = false
      @shared_meters : ChannelMeters = ChannelMeters.new(BusMeter.new)
      @target : Int32

      def initialize(@sample_rate : Int32, latency : Time::Span, @period : Time::Span, @config : MixerConfig?)
        @target = (latency.total_seconds * @sample_rate).ceil.to_i32.clamp(256, 32_768)
        @thread = Garnet::OwnerThread.new("garnet-audio") { work }
      end

      # Pushes as many *commands* as fit and keeps the rest, in order, for the
      # next frame. Only a burst over `COMMAND_CAPACITY` within one mixer tick
      # is deferred; nothing is dropped while the mixer thread runs.
      def submit(commands : Array(Output::Command), seconds : Float32) : Nil
        return commands.clear if @closed || @stopped.get(:acquire)
        return if commands.empty?
        sent = 0
        commands.each do |command|
          break unless @commands.try_push(command)
          sent += 1
        end
        if sent == commands.size
          commands.clear
        elsif sent > 0
          commands.delete_at(0, sent)
        end
        # The mixer thread checks the queue under this lock before sleeping,
        # so taking it here cannot lose the wake-up.
        @lock.synchronize { @wake.signal } if sent > 0
      end

      def collect(into : Array(CueFinished | OutputError), output : Output) : Nil
        @completions.drain { |event| into << event }
        @lock.synchronize do
          {% if flag?(:garnet_profile) %}
            @profile = @shared_profile
            @readings.clear
            @readings.concat(@shared_readings)
          {% end %}
          output.report_playlists(@stopped.get(:acquire) ? nil : @shared_playlists)
          @stats = @shared_stats
          @sample_clock = @shared_clock
          @device_running = @shared_running
          @channel_meters = @shared_meters
        end
      end

      protected def update(&) : Nil
        @lock.synchronize do
          yield
          @wake.signal
        end
      end

      def close : Nil
        thread = @thread || return
        @thread = nil
        @lock.synchronize do
          @closed = true
          @wake.signal
        end
        thread.join
      end

      private def work : Nil
        owned = nil.as(Engine?)
        device = nil.as(Device?)
        owned = engine = Engine.new(@sample_rate, @config)
        begin
          device = Device.new(@sample_rate, {4096, @target * 2}.max.clamp(256, 65_536))
        rescue ex : Error
          @overflow << OutputError.new("Audio device unavailable: #{ex.message}")
        end
        scratch = Slice(Float32).new(1024)
        started = false
        last = Time.instant
        loop do
          # Native releases that GC finalizers deferred to this thread.
          ReleaseQueue.drain_current
          Kino::Device::ReleaseQueue.drain_current
          want = false
          closed = false
          @lock.synchronize do
            want = running?
            closed = @closed
          end
          break if closed
          @commands.drain { |command| engine.apply(command) }
          now = Time.instant
          if output = device
            if want && !started
              output.pump(engine.mixer, @target)
              output.start
              started = true
            elsif !want && started
              output.stop
              started = false
            end
            output.pump(engine.mixer, @target) if started
          elsif want
            # No device: keep the clock and completions moving in real time.
            frames = ((now - last).total_seconds * @sample_rate).to_i
            while frames > 0
              count = {frames, scratch.size // 2}.min
              engine.mixer.render(scratch[0, count * 2])
              frames -= count
            end
          end
          last = now
          engine.drain(@overflow)
          stats = device.try(&.stats)
          meters = engine.snapshot_meters
          engine.capture_playlists(@worker_playlists)
          {% if flag?(:garnet_profile) %}
            profile = engine.mixer.profile_snapshot
            engine.capture_voices(@worker_readings)
          {% end %}
          @lock.synchronize do
            {% if flag?(:garnet_profile) %}
              @shared_profile = profile
              @shared_readings, @worker_readings = @worker_readings, @shared_readings
            {% end %}
            @shared_playlists, @worker_playlists = @worker_playlists, @shared_playlists
            @shared_stats = stats
            @shared_clock = engine.mixer.sample_clock
            @shared_running = started
            @shared_meters = meters
            # Once the world receives a completion it must also see the
            # snapshot without that cue, even when profiling is disabled.
            publish
            @wake.wait(@lock, @period) { } if !@closed && @commands.empty?
          end
        end
      rescue ex
        @overflow << OutputError.new("Audio thread stopped: #{ex.message}")
        publish
      ensure
        @stopped.set(true, :release)
        begin
          device.try &.close
        ensure
          begin
            owned.try &.close
          ensure
            # The thread ends here: run what is left and drop its queue, so
            # later releases for it run wherever they are finalized.
            ReleaseQueue.retire
            Kino::Device::ReleaseQueue.retire
          end
        end
      end

      # Pushes overflowed completions in order, keeping any that still don't fit.
      private def publish : Nil
        pending = @overflow
        return if pending.empty?
        sent = 0
        pending.each do |event|
          break unless @completions.try_push(event)
          sent += 1
        end
        if sent == pending.size
          pending.clear
        elsif sent > 0
          pending.delete_at(0, sent)
        end
      end
    end
  end
end

{% if flag?(:garnet_profile) %}
  require "./voice_profile"
{% end %}
