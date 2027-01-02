require "json"
require "./mixer"
require "./bank_pattern"

module Garnet::Audio
  # Selection mode for a `SfxGroup` inside a `SfxBank` (`garnet-sfx-bank-v1`).
  enum SelectionMode
    WeightedNoRepeat
    Random
    Sequence
    Switch
    Shuffle

    def wire_name : String
      to_s.underscore
    end

    def self.from_wire(name : String) : self
      case name
      when "weighted_no_repeat" then WeightedNoRepeat
      when "random"             then Random
      when "sequence"           then Sequence
      when "shuffle"            then Shuffle
      when "switch"             then Switch
      else                           raise ArgumentError.new("Unknown SFX selection mode #{name}")
      end
    end
  end

  # One variation entry inside a `SfxGroup`.
  record VariationEntry, sound : String, weight : Float64 = 1.0, gain : Float32 = 1.0_f32, pitch : Float32 = 1.0_f32 do
    def to_json_any : JSON::Any
      JSON::Any.new({
        "sound"  => JSON::Any.new(sound),
        "weight" => JSON::Any.new(weight),
        "gain"   => JSON::Any.new(gain.to_f64),
        "pitch"  => JSON::Any.new(pitch.to_f64),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("VariationEntry must be an object")
      sound = obj["sound"]?.try(&.as_s?) || raise ArgumentError.new("VariationEntry requires sound")
      weight = obj["weight"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0
      gain = (obj["gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      pitch = (obj["pitch"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      raise ArgumentError.new("Variation weight must be > 0") unless weight > 0.0
      new(sound, weight, gain, pitch)
    end
  end

  # One named SFX group with weighted no-repeat shuffle, pitch/gain jitter,
  # cooldowns, voice limits, and sequence/switch modes.
  record SfxGroup,
    name : String,
    entries : Array(VariationEntry),
    mode : SelectionMode = SelectionMode::WeightedNoRepeat,
    bus : String = "sfx",
    gain : Float32 = 1.0_f32,
    gain_jitter : Float32 = 0.0_f32,
    pitch : Float32 = 1.0_f32,
    pitch_jitter : Float32 = 0.0_f32,
    cooldown_seconds : Float64 = 0.0,
    max_voices : Int32 = 8,
    switch_parameter : String? = nil,
    switch_cases : Hash(String, Int32) = {} of String => Int32,
    pattern : BankPattern? = nil,
    voice_policy : String = "reject",
    voice_release_ms : Float64 = 0.0,
    avoid_last : Int32 = 1 do
    VOICE_POLICIES = %w[reject stop_oldest stop_quietest]

    # Keep the configured window when entries are removed, but always
    # leave at least one entry playable.
    def repeat_window : Int32
      return 0 unless mode.weighted_no_repeat? || mode.shuffle?
      ::Math.min(avoid_last, entries.size - 1)
    end

    def validate : Nil
      raise ArgumentError.new("SFX group name cannot be empty") if name.strip.empty?
      raise ArgumentError.new("SFX group #{name} must have at least one variation") if entries.empty?
      raise ArgumentError.new("SFX group #{name} cooldown must be >= 0") if cooldown_seconds < 0.0
      raise ArgumentError.new("SFX group #{name} max_voices must be > 0") if max_voices <= 0
      raise ArgumentError.new("Unknown SFX voice policy #{voice_policy}") unless VOICE_POLICIES.includes?(voice_policy)
      raise ArgumentError.new("SFX voice release must be 0..60000 ms") unless (0.0..60000.0).includes?(voice_release_ms)
      raise ArgumentError.new("SFX avoid_last must be positive") unless avoid_last > 0
      pattern.try(&.validate)
      switch_cases.each do |key, idx|
        unless 0 <= idx < entries.size
          raise ArgumentError.new("SFX group #{name} switch case #{key} index #{idx} out of range")
        end
      end
    end

    def to_json_any : JSON::Any
      cases = {} of String => JSON::Any
      switch_cases.each { |key, idx| cases[key] = JSON::Any.new(idx.to_i64) }
      fields = {
        "name"             => JSON::Any.new(name),
        "mode"             => JSON::Any.new(mode.wire_name),
        "bus"              => JSON::Any.new(bus),
        "gain"             => JSON::Any.new(gain.to_f64),
        "gain_jitter"      => JSON::Any.new(gain_jitter.to_f64),
        "pitch"            => JSON::Any.new(pitch.to_f64),
        "pitch_jitter"     => JSON::Any.new(pitch_jitter.to_f64),
        "cooldown_seconds" => JSON::Any.new(cooldown_seconds),
        "max_voices"       => JSON::Any.new(max_voices.to_i64),
        "entries"          => JSON::Any.new(entries.map(&.to_json_any)),
      }
      fields["avoid_last"] = JSON::Any.new(avoid_last.to_i64) unless avoid_last == 1
      fields["voice_policy"] = JSON::Any.new(voice_policy) unless voice_policy == "reject"
      fields["voice_release_ms"] = JSON::Any.new(voice_release_ms) unless voice_release_ms.zero?
      switch_parameter.try { |param| fields["switch_parameter"] = JSON::Any.new(param) }
      pattern.try { |settings| fields["pattern"] = settings.to_json_any }
      fields["switch_cases"] = JSON::Any.new(cases) unless cases.empty?
      JSON::Any.new(fields)
    end

    def self.from_json_any(name : String, node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("SfxGroup must be an object")
      mode = SelectionMode.from_wire(obj["mode"]?.try(&.as_s?) || "weighted_no_repeat")
      bus = obj["bus"]?.try(&.as_s?) || "sfx"
      raw_entries = obj["entries"]?.try(&.as_a?) || raise ArgumentError.new("SfxGroup #{name} requires entries")
      entries = raw_entries.map { |item| VariationEntry.from_json_any(item) }
      cases = {} of String => Int32
      if raw_cases = obj["switch_cases"]?.try(&.as_h?)
        raw_cases.each { |key, val| cases[key] = val.as_i }
      end
      group = new(
        name: name,
        entries: entries,
        mode: mode,
        bus: bus,
        gain: parse_num(obj, "gain", 1.0).to_f32,
        gain_jitter: parse_num(obj, "gain_jitter", 0.0).to_f32,
        pitch: parse_num(obj, "pitch", 1.0).to_f32,
        pitch_jitter: parse_num(obj, "pitch_jitter", 0.0).to_f32,
        cooldown_seconds: parse_num(obj, "cooldown_seconds", 0.0),
        voice_policy: obj["voice_policy"]?.try { |v| v.as_s? || raise ArgumentError.new("Expected an SFX voice policy") } || "reject",
        voice_release_ms: obj["voice_release_ms"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f64) || raise ArgumentError.new("Expected a numeric SFX voice release") } || 0.0,
        avoid_last: parse_avoid_last(obj["avoid_last"]?),
        max_voices: obj["max_voices"]?.try(&.as_i?) || 8,
        switch_parameter: obj["switch_parameter"]?.try(&.as_s?),
        switch_cases: cases,
        pattern: obj["pattern"]?.try { |raw| BankPattern.from_json_any(raw) },
      )
      group.validate
      group
    end

    private def self.parse_avoid_last(value : JSON::Any?) : Int32
      return 1 unless value
      count = value.as_i64?
      raise ArgumentError.new("Invalid SFX avoid_last") unless count && 1 <= count <= Int32::MAX
      count.to_i
    end

    private def self.parse_num(obj : Hash(String, JSON::Any), key : String, default : Float64) : Float64
      obj[key]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || default
    end
  end

  # Sound Variation Bank asset (`garnet-sfx-bank-v1`, `.sfxbank.json`).
  class SfxBank
    VERSION = 1
    FORMAT  = "garnet-sfx-bank-v1"

    getter groups : Hash(String, SfxGroup)

    def initialize(@groups : Hash(String, SfxGroup) = {} of String => SfxGroup)
      @groups.each_value(&.validate)
    end

    def to_json_any : JSON::Any
      raw_groups = {} of String => JSON::Any
      @groups.each { |name, group| raw_groups[name] = group.to_json_any }
      JSON::Any.new({
        "version" => JSON::Any.new(VERSION.to_i64),
        "format"  => JSON::Any.new(FORMAT),
        "groups"  => JSON::Any.new(raw_groups),
      })
    end

    def to_json : String
      to_json_any.to_pretty_json + "\n"
    end

    def self.from_json(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? JSON.parse(source) : source
      obj = tree.as_h? || raise ArgumentError.new("SfxBank must be a JSON object")
      ver = obj["version"]?.try(&.as_i?) || raise ArgumentError.new("SfxBank requires version")
      raise ArgumentError.new("Unsupported SfxBank version #{ver}") unless ver == VERSION
      if fmt = obj["format"]?.try(&.as_s?)
        raise ArgumentError.new("Unsupported SfxBank format #{fmt}") unless fmt == FORMAT
      end
      groups = {} of String => SfxGroup
      if raw = obj["groups"]?.try(&.as_h?)
        raw.each { |name, val| groups[name] = SfxGroup.from_json_any(name, val) }
      end
      new(groups)
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end

  class Mixer
    # Private pattern voices have no public completion to queue. An immediate
    # swap can reuse their slot even at the hard mixer limit.
    # :nodoc:
    def bank_slot_available?(prior : Voice?, release : UInt64) : Bool
      return true if voice_available?
      return false unless prior && release.zero?
      private_bank_voice?(playback(prior))
    end

    private def private_bank_voice?(state)
      (state.is_a?(Playback) && !state.notify?) || (state.is_a?(Streaming) && !!state.pattern)
    end

    # Prepare the new decoder before stopping or fading a working voice.
    # :nodoc:
    def play_bank_voice(sound : Sound | MusicStream, bus : Bus, gain : Float32, pitch : Float32, pan : Float32,
                        notify : Bool, prior : Voice?, release : UInt64) : Voice
      check_owner
      check_bus(bus)
      check_gain(gain)
      check_pitch(pitch)
      check_pan(pan)
      raise Error.new("Mixer full") unless bank_slot_available?(prior, release)
      old = prior.try { |id| playback(id) }
      raise ArgumentError.new("Invalid bank voice") if old.is_a?(SourcePlayback)
      state = if sound.is_a?(Sound)
                Playback.new(sound, bus.index, @sample_clock, gain, pitch, pan, nil, notify: notify)
              else
                region = sound.frames.try { |frames| StreamRegion.new(0, frames) }
                stream = Streaming.new(sound.path, sample_rate, bus.index, @sample_clock, gain, pan, false, 4096, nil, region)
                stream.pitch_param.set(pitch.to_f64)
                stream
              end
      if prior && old
        if release.zero?
          stop(prior, notify: !private_bank_voice?(old))
        else
          old.release = BankRelease.new(@sample_clock + release, release)
        end
      end
      voice = reserve_voice
      @voices[voice] = state
      voice
    end
  end

  # One triggered variation result from `SfxBankPlayer#trigger`.
  record BankPlayResult, voice : Voice, sound_id : String, entry_index : Int32, gain : Float32, pitch : Float32, replaced : Voice? = nil

  # Stateful player for a `SfxBank` enforcing weighted no-repeat shuffle,
  # pitch/gain jitter, sample-clock cooldowns, voice limits, sequences and switches.
  class SfxBankPlayer
    private class GroupState
      getter last_draw : Array(Int64)
      getter draws = 0_i64

      def initialize(group : SfxGroup)
        @last_draw = Array.new(group.repeat_window > 0 ? group.entries.size : 0, 0_i64)
      end

      def record_draw(index)
        return if @last_draw.empty?
        @draws += 1
        @last_draw[index] = @draws
      end

      # Draw numbers are one-based. Shuffle excludes the current cycle
      # as well as any recent entries from the previous cycle.
      def cutoff(group)
        window = group.repeat_window
        window = ::Math.max(window, draws % group.entries.size) if group.mode.shuffle?
        ::Math.max(0_i64, draws - window)
      end

      property sequence_index : Int32 = 0
      property last_played_frame : UInt64? = nil
      getter active_voices = [] of Voice
    end

    getter bank : SfxBank
    @sounds : Hash(String, Sound)
    @mixer : Mixer
    @buses : Hash(String, Bus)
    @rng : Random
    @states = {} of String => GroupState

    def initialize(@bank : SfxBank, @sounds : Hash(String, Sound), @mixer : Mixer,
                   @buses : Hash(String, Bus) = {} of String => Bus, *, seed : Int64? = nil,
                   @streams : Hash(String, MusicStream) = {} of String => MusicStream)
      @rng = seed ? Random.new(seed) : Random.new
    end

    getter last_skip : String?

    # Start a saved group pattern or preview explicit settings without
    # altering the bank. The observer runs synchronously on the mixer owner.
    def start_pattern(group_name : String, pattern : BankPattern? = nil, *,
                      parameters : Hash(String, String) = {} of String => String,
                      observer : Proc(BankAttempt, Nil)? = nil, intensity : Float64 = 0.0) : BankPlayback
      group = @bank.groups[group_name]? || raise ArgumentError.new("Unknown SFX group #{group_name}")
      settings = pattern || group.pattern || raise ArgumentError.new("No pattern saved for #{group_name}")
      settings.validate
      group.entries.each { |entry| clip(entry.sound, settings.after_clip) }
      run = BankPlayback.new(self, @mixer, group_name, settings, parameters.dup, observer, intensity)
      @mixer.schedule_pattern(run, @buses[group.bus]? || @mixer.master)
      run
    end

    private def clip(name, measured = false)
      sound = @sounds[name]?
      stream = @streams[name]?
      raise ArgumentError.new("Multiple sources for #{name}") if sound && stream
      return sound if sound
      raise ArgumentError.new("Missing sound #{name}") unless stream
      raise ArgumentError.new("Invalid streaming path for #{name}") if stream.path.includes?('\0')
      if measured && !stream.frames
        raise ArgumentError.new("Measure stream #{name} for after_clip timing")
      end
      if stream.sample_rate && stream.sample_rate != @mixer.sample_rate
        raise ArgumentError.new("Measure stream #{name} at the mixer sample rate")
      end
      stream
    end

    # :nodoc:
    def duration_frames(result : BankPlayResult) : UInt64
      sound = clip(result.sound_id, true)
      if sound.is_a?(Sound)
        (sound.frames.to_f64 * @mixer.sample_rate / (sound.sample_rate.to_f64 * result.pitch)).ceil.to_u64
      else
        frames = sound.frames || raise ArgumentError.new("Missing stream duration")
        (frames.to_f64 / result.pitch).ceil.to_u64
      end
    end

    private def replacement(group, voices)
      case group.voice_policy
      when "stop_oldest"   then voices.first
      when "stop_quietest" then voices.min_by { |voice| @mixer.gain(voice) }
      end
    end

    # Triggers group *group_name*, returning `nil` if suppressed by cooldown or
    # voice limit.
    def trigger(group_name : String, *, parameters : Hash(String, String) = {} of String => String,
                gain_scale : Float32 = 1.0_f32, pan : Float32 = 0.0_f32) : BankPlayResult?
      attempt(group_name, parameters, gain_scale, pan, @rng, notify: true)
    end

    # :nodoc:
    def attempt(group_name, parameters, gain_scale, pan, rng, *, notify : Bool, pitch_scale : Float32 = 1_f32) : BankPlayResult?
      group = @bank.groups[group_name]? || raise ArgumentError.new("Unknown SFX group #{group_name}")
      @last_skip = nil
      state = @states[group_name] ||= GroupState.new(group)
      now = @mixer.sample_clock

      if group.cooldown_seconds > 0.0 && (last = state.last_played_frame)
        min_frames = (group.cooldown_seconds * @mixer.sample_rate).round.to_u64
        return suppress("Cooldown") if now - last < min_frames
      end

      state.active_voices.select! { |voice| @mixer.active?(voice) }
      if state.active_voices.size >= group.max_voices
        prior = replacement(group, state.active_voices) || return suppress("Group voice limit")
      end
      release = (group.voice_release_ms * @mixer.sample_rate / 1000).round.to_u64
      return suppress("Mixer full") unless @mixer.bank_slot_available?(prior, release)

      entry_idx = pick_entry_index(group, state, parameters, rng)
      entry = group.entries[entry_idx]
      sound = clip(entry.sound)
      bus = @buses[group.bus]? || @mixer.master

      gain = apply_jitter(group.gain * entry.gain * gain_scale, group.gain_jitter, rng).clamp(0_f32, 1_f32)
      pitch = apply_jitter(group.pitch * entry.pitch * pitch_scale, group.pitch_jitter, rng).clamp(0.1_f32, 4.0_f32)

      voice = @mixer.play_bank_voice(sound, bus, gain, pitch, pan, notify, prior, release)
      state.active_voices.delete(prior) if prior
      state.sequence_index = entry_idx + 1 if group.mode.sequence?
      state.record_draw(entry_idx)
      state.last_played_frame = now
      state.active_voices << voice
      BankPlayResult.new(voice, entry.sound, entry_idx, gain, pitch, prior)
    end

    private def suppress(reason) : Nil
      @last_skip = reason
    end

    private def pick_entry_index(group : SfxGroup, state : GroupState, parameters : Hash(String, String), rng) : Int32
      case group.mode
      in .sequence?
        state.sequence_index % group.entries.size
      in .switch?
        param = group.switch_parameter
        val = param ? parameters[param]? : nil
        (val && group.switch_cases[val]?) || 0
      in .random?, .weighted_no_repeat?, .shuffle?
        pick_weighted(group.entries, rng, state.last_draw, state.cutoff(group))
      end
    end

    private def pick_weighted(entries, rng, last_draw, cutoff) : Int32
      total = 0.0
      entries.each_with_index do |entry, idx|
        total += entry.weight if last_draw.empty? || last_draw[idx] <= cutoff
      end
      return 0 if total <= 0.0
      roll = rng.rand * total
      accum = 0.0
      last = 0
      entries.each_with_index do |entry, idx|
        next unless last_draw.empty? || last_draw[idx] <= cutoff
        last = idx
        accum += entry.weight
        return idx if roll <= accum
      end
      last
    end

    private def apply_jitter(base : Float32, jitter : Float32, rng) : Float32
      return base if jitter <= 0_f32
      offset = (rng.rand * 2.0 - 1.0).to_f32 * jitter
      base + offset
    end
  end
end
