require "json"
require "./mixer"
require "./music_transition"
require "./music_playlist"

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
    getter playlist : MusicPlaylist?
    getter transitions : Array(MusicTransition)

    def initialize(@bpm : Float64, @beats_per_bar : Int32 = 4, @bus : String = "music",
                   @stems : Array(MusicStem) = [] of MusicStem,
                   @states : Hash(String, MusicState) = {} of String => MusicState,
                   @initial_state : String = "default",
                   @transitions : Array(MusicTransition) = [] of MusicTransition, @playlist : MusicPlaylist? = nil)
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
      pairs = Set(Tuple(String, String)).new
      @transitions.each do |rule|
        rule.validate(@states, stem_names)
        raise ArgumentError.new("Duplicate transition #{rule.from} → #{rule.to}") unless pairs.add?({rule.from, rule.to})
      end
      @states.each_value do |state|
        state.stem_gains.each_key do |stem_name|
          raise ArgumentError.new("Music state #{state.name} references unknown stem #{stem_name}") unless stem_names.includes?(stem_name)
        end
      end
    end

    # Only loop grids need the exact decoded length before playback.
    def loop_sounds : Array(String)
      anchors = @transitions.compact_map(&.anchor).to_set
      @stems.select { |stem| anchors.includes?(stem.name) }.map(&.sound).uniq!
    end

    # A destination override wins over a source override at equal specificity.
    def transition(from : String, to : String) : MusicTransition
      [{from, to}, {"*", to}, {from, "*"}, {"*", "*"}].each do |pair|
        if match = @transitions.find { |rule| {rule.from, rule.to} == pair }
          return match
        end
      end
      MusicTransition.new(from, to)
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
      data = JSON::Any.new({
        "version"       => JSON::Any.new(VERSION.to_i64),
        "format"        => JSON::Any.new(FORMAT),
        "bpm"           => JSON::Any.new(@bpm),
        "beats_per_bar" => JSON::Any.new(@beats_per_bar.to_i64),
        "bus"           => JSON::Any.new(@bus),
        "stems"         => JSON::Any.new(@stems.map(&.to_json_any)),
        "states"        => JSON::Any.new(raw_states),
        "initial_state" => JSON::Any.new(@initial_state),
        "transitions"   => JSON::Any.new(@transitions.map(&.to_json_any)),
      })
      @playlist.try { |list| data.as_h["playlist"] = list.to_json_any }
      data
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
      rules = [] of MusicTransition
      if raw = obj["transitions"]?
        items = raw.as_a? || raise ArgumentError.new("Music transitions must be an array")
        rules = items.map { |item| MusicTransition.from_json_any(item) }
      end
      playlist = obj["playlist"]?.try { |item| MusicPlaylist.from_json_any(item) }
      new(bpm, bpb, bus, stems, states, initial, rules, playlist)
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

  # File-backed stem. Only loop anchors need a measurement pass. Run that
  # pass off the mixer thread, retaining just the frame count at its rate.
  struct MusicStream
    getter path : String
    getter frames : Int64?
    getter sample_rate : Int32?

    def initialize(@path : String)
    end

    private def initialize(@path : String, @frames : Int64, @sample_rate : Int32)
    end

    def self.measure(path : String, sample_rate : Int32 = SAMPLE_RATE) : self
      measure(path, sample_rate) { }
    end

    def self.measure(path : String, sample_rate : Int32 = SAMPLE_RATE, &) : self
      Audio.check_rate(sample_rate)
      File.open(path, "rb") do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: sample_rate, channels: 2)
        block = Slice(Float32).new(8192)
        while decoder.read(block) > 0
          yield decoder.current_frame
        end
        raise Error.new("Empty music stream: #{path}") if decoder.current_frame == 0
        new(path, decoder.current_frame, sample_rate)
      end
    rescue ex : Kino::Audio::Error | IO::Error
      raise Error.new("Could not measure music stream: #{path} (#{ex.message})")
    end
  end

  # Plays all stems of an `AdaptiveMusic` track sample-accurately in lockstep
  # and schedules crossfades and one-shot accents on the same sample clock.
  class AdaptiveMusicPlayer
    getter music : AdaptiveMusic
    getter current_state : String
    getter start_frame : UInt64 = 0_u64
    getter? playing : Bool = false
    getter voices = {} of String => Voice
    getter transition_frame : UInt64?
    getter fade_frames = 0_u64
    getter accent_frame : UInt64?
    getter accent_voice : Voice?
    getter? streamed_accent = false
    @prior_state : String?
    @accents = [] of Voice

    @sounds : Hash(String, Sound)
    @mixer : Mixer
    @bus : Bus

    def initialize(@music : AdaptiveMusic, @sounds : Hash(String, Sound), @mixer : Mixer, bus : Bus? = nil,
                   *, streams : Hash(String, MusicStream) = {} of String => MusicStream)
      @streams = streams.dup
      @music.loop_sounds.each do |name|
        if (stream = @streams[name]?) && stream.sample_rate != @mixer.sample_rate
          raise ArgumentError.new("Measure loop anchor #{name} at #{@mixer.sample_rate} Hz before playback")
        end
      end
      @bus = bus || @mixer.master
      @current_state = @music.initial_state
    end

    def streamed_stems : Array(String)
      @music.stems.select { |stem| @streams.has_key?(stem.sound) }.map(&.name)
    end

    # Starts every stem simultaneously at *at* (defaults to the current sample clock).
    def start(at : UInt64 = @mixer.sample_clock) : Nil
      stop if @playing
      @start_frame = at
      state = @music.states[@current_state]
      @music.stems.each do |stem|
        target_gain = ((state.stem_gains[stem.name]? || 0_f32) * stem.gain).clamp(0_f32, 1_f32)
        @voices[stem.name] = start_stem(stem, target_gain, at)
      end
      @playing = true
    rescue ex
      stop
      raise ex
    end

    private def start_stem(stem, gain, at)
      if stream = @streams[stem.sound]?
        @mixer.play_stream(stream.path, bus: @bus, gain: gain, at: at, loop: true)
      else
        sound = @sounds[stem.sound]? || raise ArgumentError.new("Music stem sound #{stem.sound} is not loaded")
        @mixer.play(sound, bus: @bus, gain: gain, at: at, loop_frames: {0, sound.frames})
      end
    end

    def stop : Nil
      @voices.each_value do |voice|
        @mixer.stop(voice, notify: false) if @mixer.active?(voice)
      end
      @voices.clear
      @accents.each { |voice| @mixer.stop(voice, notify: false) if @mixer.active?(voice) }
      @accents.clear
      @accent_voice = nil
      @streamed_accent = false
      @accent_frame = nil
      @transition_frame = nil
      @fade_frames = 0_u64
      @prior_state = nil
      @playing = false
    end

    # current_state is the requested target for compatibility. A second
    # request before the boundary resolves against the still-audible state.
    def source_state : String
      pending? ? (@prior_state || @current_state) : @current_state
    end

    def pending? : Bool
      @transition_frame.try { |frame| frame > @mixer.sample_clock } || false
    end

    # Explicit keyword arguments override the corresponding asset settings.
    def transition_to(state_name : String, *, quantize_bars : Int32? = nil,
                      crossfade_beats : Float64? = nil, accent_stream : MusicStream? = nil) : Tuple(UInt64, UInt64)
      state = @music.states[state_name]? || raise ArgumentError.new("Unknown music state #{state_name}")
      source = source_state
      rule = @music.transition(source, state_name)
      duration = beat_frames(crossfade_beats || rule.fade_beats)
      lead = beat_frames(rule.lead_beats)
      start_at = boundary(rule, quantize_bars, lead)
      raise ArgumentError.new("Fade exceeds the sample clock") if duration > UInt64::MAX - start_at

      if @playing
        schedule_accent(rule.accent, start_at - lead, accent_stream)
        @music.stems.each do |stem|
          voice = @voices[stem.name]? || next
          next unless @mixer.active?(voice)
          target_gain = ((state.stem_gains[stem.name]? || 0_f32) * stem.gain).clamp(0_f32, 1_f32)
          @mixer.ramp_voice_gain(voice, target_gain, start_frame: start_at, duration_frames: duration, equal_power: rule.curve == "equal_power")
        end
        @prior_state = source
        @transition_frame = start_at
        @fade_frames = duration
      end
      @current_state = state_name
      {start_at, duration}
    end

    # A stem can stream while the same recording is preloaded as a pickup.
    private def accent_source(name, override)
      unless name
        raise ArgumentError.new("Transition has no accent to override") if override
        return
      end
      override || @sounds[name]? || @streams[name]? || raise ArgumentError.new("Music accent #{name} is not loaded")
    end

    private def schedule_accent(name, at, override)
      source = accent_source(name, override)
      prior = @accent_voice if pending?
      prior = nil if prior && !@mixer.active?(prior)
      voice = if source.is_a?(MusicStream)
                if prior
                  @mixer.replace_music_stream(prior, source.path, @bus, at)
                else
                  @mixer.play_stream(source.path, bus: @bus, at: at)
                end
              else
                @mixer.stop(prior, notify: false) if prior
                @mixer.play(source, bus: @bus, at: at) if source
              end
      @accents.select! { |item| @mixer.active?(item) }
      @streamed_accent = source.is_a?(MusicStream)
      @accent_frame = voice ? at : nil
      @accent_voice = voice
      @accents << voice if voice
    end

    private def beat_frames(beats)
      frames = beats * @music.frames_per_beat(@mixer.sample_rate)
      raise ArgumentError.new("Invalid beat duration") unless frames.finite? && frames >= 0 && frames < UInt64::MAX.to_f64
      frames.round.to_u64
    end

    def next_bar_frame(quantize_bars : Int32 = 1) : UInt64
      boundary(MusicTransition.new("*", "*"), quantize_bars, 0_u64)
    end

    private def boundary(rule, bars, lead)
      raise ArgumentError.new("quantize_bars must be >= 0") if bars && bars < 0
      return @mixer.sample_clock unless @playing
      earliest = {@mixer.sample_clock, @start_frame}.max + lead
      beat = @music.frames_per_beat(@mixer.sample_rate)
      period = if bars
                 beat * @music.beats_per_bar * bars
               else
                 grid_period(rule, beat)
               end
      return earliest if period == 0
      # Round the absolute boundary once. Accumulating a rounded beat length
      # drifts at fractional tempos and can skip a boundary when re-queued.
      elapsed = earliest - @start_frame
      index = (elapsed / period).floor
      offset = (index * period).round
      offset = ((index + 1) * period).round if offset < elapsed
      @start_frame + offset.to_u64
    rescue OverflowError
      raise ArgumentError.new("Transition exceeds the sample clock")
    end

    private def grid_period(rule, beat)
      case rule.grid
      when "now"      then 0.0
      when "division" then beat / rule.count
      when "beat"     then beat * rule.count
      when "loop"
        stem = @music.stems.find! { |item| item.name == rule.anchor }
        if frames = @streams[stem.sound]?.try(&.frames)
          return frames.to_f64 * rule.count
        end
        clip = @sounds[stem.sound]
        clip.frames.to_f64 * @mixer.sample_rate / clip.sample_rate * rule.count
      else beat * @music.beats_per_bar * rule.count
      end
    end
  end
end
