require "json"
require "./mixer"

module Garnet::Audio
  # One synchronized looping stem inside an `AdaptiveMusic` track (`garnet-adaptive-music-v1`).
  record MusicStem, name : String, sound : String, gain : Float32 = 1.0_f32 do
    def to_json_any : JSON::Any
      JSON::Any.new({
        "name"  => JSON::Any.new(name),
        "sound" => JSON::Any.new(sound),
        "gain"  => JSON::Any.new(gain.to_f64),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("MusicStem must be an object")
      name = obj["name"]?.try(&.as_s?) || raise ArgumentError.new("MusicStem requires name")
      sound = obj["sound"]?.try(&.as_s?) || raise ArgumentError.new("MusicStem requires sound")
      gain = (obj["gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      raise ArgumentError.new("MusicStem gain must be in 0..1") unless (0_f32..1_f32).includes?(gain)
      new(name, sound, gain)
    end
  end

  # One gameplay/zone state mapping stem names to target gains (`0.0..1.0`).
  record MusicState, name : String, stem_gains : Hash(String, Float32) do
    def to_json_any : JSON::Any
      raw = {} of String => JSON::Any
      stem_gains.each { |stem, val| raw[stem] = JSON::Any.new(val.to_f64) }
      JSON::Any.new({
        "name"       => JSON::Any.new(name),
        "stem_gains" => JSON::Any.new(raw),
      })
    end

    def self.from_json_any(name : String, node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("MusicState must be an object")
      raw = obj["stem_gains"]?.try(&.as_h?) || {} of String => JSON::Any
      gains = {} of String => Float32
      raw.each do |stem, val|
        gain = (val.as_f? || val.as_i64?.try(&.to_f64) || raise ArgumentError.new("Stem gain must be numeric")).to_f32
        raise ArgumentError.new("Stem gain for #{stem} must be in 0..1") unless (0_f32..1_f32).includes?(gain)
        gains[stem] = gain
      end
      new(name, gains)
    end
  end

  # Time-synced multi-stem adaptive music asset (`garnet-adaptive-music-v1`, `.music.json`).
  class AdaptiveMusic
    VERSION = 1
    FORMAT  = "garnet-adaptive-music-v1"

    getter bpm : Float64
    getter beats_per_bar : Int32
    getter bus : String
    getter stems : Array(MusicStem)
    getter states : Hash(String, MusicState)
    getter initial_state : String

    def initialize(@bpm : Float64, @beats_per_bar : Int32 = 4, @bus : String = "music",
                   @stems : Array(MusicStem) = [] of MusicStem,
                   @states : Hash(String, MusicState) = {} of String => MusicState,
                   @initial_state : String = "default")
      raise ArgumentError.new("BPM must be > 0") unless @bpm.finite? && @bpm > 0.0
      raise ArgumentError.new("beats_per_bar must be > 0") unless @beats_per_bar > 0
      raise ArgumentError.new("AdaptiveMusic requires at least one stem") if @stems.empty?
      stem_names = Set(String).new
      @stems.each do |stem|
        raise ArgumentError.new("Duplicate stem #{stem.name}") unless stem_names.add?(stem.name)
      end
      unless @states.has_key?(@initial_state)
        raise ArgumentError.new("Initial music state #{@initial_state} is not defined")
      end
      @states.each_value do |state|
        state.stem_gains.each_key do |stem_name|
          raise ArgumentError.new("Music state #{state.name} references unknown stem #{stem_name}") unless stem_names.includes?(stem_name)
        end
      end
    end

    def frames_per_beat(sample_rate : Int32) : Float64
      sample_rate * 60.0 / @bpm
    end

    def frames_per_bar(sample_rate : Int32) : UInt64
      (frames_per_beat(sample_rate) * @beats_per_bar).round.to_u64
    end

    def to_json_any : JSON::Any
      raw_states = {} of String => JSON::Any
      @states.each { |name, state| raw_states[name] = state.to_json_any }
      JSON::Any.new({
        "version"       => JSON::Any.new(VERSION.to_i64),
        "format"        => JSON::Any.new(FORMAT),
        "bpm"           => JSON::Any.new(@bpm),
        "beats_per_bar" => JSON::Any.new(@beats_per_bar.to_i64),
        "bus"           => JSON::Any.new(@bus),
        "stems"         => JSON::Any.new(@stems.map(&.to_json_any)),
        "states"        => JSON::Any.new(raw_states),
        "initial_state" => JSON::Any.new(@initial_state),
      })
    end

    def to_json : String
      to_json_any.to_pretty_json + "\n"
    end

    def self.from_json(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? JSON.parse(source) : source
      obj = tree.as_h? || raise ArgumentError.new("AdaptiveMusic must be a JSON object")
      validate_header(obj)
      bpm = obj["bpm"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || raise ArgumentError.new("AdaptiveMusic requires bpm")
      bpb = obj["beats_per_bar"]?.try(&.as_i?) || 4
      bus = obj["bus"]?.try(&.as_s?) || "music"
      stems = parse_stems(obj["stems"]?)
      states = parse_states(obj["states"]?)
      initial = obj["initial_state"]?.try(&.as_s?) || states.first_key? || "default"
      new(bpm, bpb, bus, stems, states, initial)
    end

    private def self.validate_header(obj : Hash(String, JSON::Any)) : Nil
      ver = obj["version"]?.try(&.as_i?) || raise ArgumentError.new("AdaptiveMusic requires version")
      raise ArgumentError.new("Unsupported AdaptiveMusic version #{ver}") unless ver == VERSION
      if fmt = obj["format"]?.try(&.as_s?)
        raise ArgumentError.new("Unsupported AdaptiveMusic format #{fmt}") unless fmt == FORMAT
      end
    end

    private def self.parse_stems(node : JSON::Any?) : Array(MusicStem)
      (node.try(&.as_a?) || [] of JSON::Any).map { |item| MusicStem.from_json_any(item) }
    end

    private def self.parse_states(node : JSON::Any?) : Hash(String, MusicState)
      states = {} of String => MusicState
      if raw_states = node.try(&.as_h?)
        raw_states.each { |name, val| states[name] = MusicState.from_json_any(name, val) }
      end
      states
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end

  # Plays all stems of an `AdaptiveMusic` track sample-accurately in lockstep
  # and schedules bar-quantized equal-power crossfades between states.
  class AdaptiveMusicPlayer
    getter music : AdaptiveMusic
    getter current_state : String
    getter start_frame : UInt64 = 0_u64
    getter? playing : Bool = false
    getter voices = {} of String => Voice

    @sounds : Hash(String, Sound)
    @mixer : Mixer
    @bus : Bus

    def initialize(@music : AdaptiveMusic, @sounds : Hash(String, Sound), @mixer : Mixer, bus : Bus? = nil)
      @bus = bus || @mixer.master
      @current_state = @music.initial_state
    end

    # Starts every stem simultaneously at *at* (defaults to the current sample clock).
    def start(at : UInt64 = @mixer.sample_clock) : Nil
      stop if @playing
      @start_frame = at
      state = @music.states[@current_state]
      @music.stems.each do |stem|
        sound = @sounds[stem.sound]? || raise ArgumentError.new("Music stem sound #{stem.sound} is not loaded")
        target_gain = ((state.stem_gains[stem.name]? || 0_f32) * stem.gain).clamp(0_f32, 1_f32)
        voice = @mixer.play(sound, bus: @bus, gain: target_gain, at: at, loop_frames: {0, sound.frames})
        @voices[stem.name] = voice
      end
      @playing = true
    end

    def stop : Nil
      @voices.each_value do |voice|
        @mixer.stop(voice, notify: false) if @mixer.active?(voice)
      end
      @voices.clear
      @playing = false
    end

    # Schedules a bar-quantized equal-power crossfade to *state_name*.
    # Returns `{transition_start_frame, duration_frames}` so callers/tests can
    # inspect the exact sample alignment.
    def transition_to(state_name : String, *, quantize_bars : Int32 = 1,
                      crossfade_beats : Float64 = 2.0) : Tuple(UInt64, UInt64)
      state = @music.states[state_name]? || raise ArgumentError.new("Unknown music state #{state_name}")
      raise ArgumentError.new("quantize_bars must be >= 0") if quantize_bars < 0
      raise ArgumentError.new("crossfade_beats must be >= 0") if crossfade_beats < 0.0

      start_at = next_bar_frame(quantize_bars)
      duration = (@music.frames_per_beat(@mixer.sample_rate) * crossfade_beats).round.to_u64

      if @playing
        @music.stems.each do |stem|
          voice = @voices[stem.name]? || next
          next unless @mixer.active?(voice)
          target_gain = ((state.stem_gains[stem.name]? || 0_f32) * stem.gain).clamp(0_f32, 1_f32)
          @mixer.ramp_voice_gain(voice, target_gain, start_frame: start_at, duration_frames: duration, equal_power: true)
        end
      end
      @current_state = state_name
      {start_at, duration}
    end

    # Exact sample frame of the next bar boundary (`quantize_bars == 0` means now).
    def next_bar_frame(quantize_bars : Int32 = 1) : UInt64
      now = @mixer.sample_clock
      return now if quantize_bars == 0 || !@playing || now <= @start_frame
      bar_frames = @music.frames_per_bar(@mixer.sample_rate) * quantize_bars.to_u64
      return now if bar_frames == 0_u64
      elapsed = now - @start_frame
      remainder = elapsed % bar_frames
      remainder == 0_u64 ? now : now + (bar_frames - remainder)
    end
  end
end
