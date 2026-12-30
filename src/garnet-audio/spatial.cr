require "./falloff"
require "garnet-math/vec"

module Garnet::Audio
  # Coordinates in the caller's world units. Emitters and listeners share a basis.
  #
  # Every API taking a `Position` also accepts a `Garnet::Math::Vec3`, so
  # scene and physics vectors can be passed directly.
  record Position, x : Float64, y : Float64, z : Float64 do
    # Creates a position from any numeric components.
    def self.new(x : Number, y : Number, z : Number) : self
      new(x.to_f64, y.to_f64, z.to_f64)
    end

    # Creates a position from a single-precision engine vector.
    def self.new(vector : Garnet::Math::Vec3) : self
      new(vector.x.to_f64, vector.y.to_f64, vector.z.to_f64)
    end

    # Returns *value* unchanged, or converts a `Garnet::Math::Vec3`.
    def self.from(value : Position | Garnet::Math::Vec3) : self
      value.is_a?(Position) ? value : new(value)
    end

    # Reports whether every component is finite.
    def finite? : Bool
      x.finite? && y.finite? && z.finite?
    end

    # Converts to a single-precision engine vector.
    def to_vec3 : Garnet::Math::Vec3
      Garnet::Math::Vec3.new(x, y, z)
    end
  end

  # A listener's world-space position and normalized stereo right axis.
  struct Listener
    getter position : Position, right : Position

    def initialize(position : Position | Garnet::Math::Vec3, right : Position | Garnet::Math::Vec3)
      @position = position = Position.from(position)
      right = Position.from(right)
      length = ::Math.hypot(::Math.hypot(right.x, right.y), right.z)
      raise ArgumentError.new("Expected a finite position and nonzero listener axis") unless @position.finite? && length.finite? && length > 0
      @right = Position.new(right.x / length, right.y / length, right.z / length)
    end

    # Constructs a Z-up listener. *yaw* is measured in radians from positive X.
    def self.from_yaw(position : Position | Garnet::Math::Vec3, yaw : Number) : self
      yaw = yaw.to_f64
      new(position, Position.new(-::Math.sin(yaw), ::Math.cos(yaw), 0.0))
    end

    # Returns `{gain, pan}` for a source heard by this listener.
    def mix_at(source : Position | Garnet::Math::Vec3, range : Number, falloff : Falloff = Falloff.new) : Tuple(Float32, Float32)
      source, range = Position.from(source), range.to_f64
      raise ArgumentError.new("Expected a finite source and positive range") unless source.finite? && range.finite? && range > 0
      dx, dy, dz = source.x - position.x, source.y - position.y, source.z - position.z
      distance = ::Math.hypot(::Math.hypot(dx, dy), dz)
      gain = falloff.gain(distance / range)
      return {0_f32, 0_f32} if gain.zero?
      pan = 0.88 * (dx*right.x + dy*right.y + dz*right.z) / {1.0, distance}.max
      {gain.to_f32, pan.to_f32.clamp(-1_f32, 1_f32)}
    end
  end

  # A one-shot for `SpatialMixer#play(cues)`. *delay* is in seconds.
  record SpatialCue, sound : Sound, position : Position, range : Float64 = 18.0, delay : Float64 = 0.0, falloff : Falloff = Falloff.new do
    # Creates a cue from an engine vector, any numeric range and a `Time::Span` or seconds delay.
    def self.new(sound : Sound, position : Garnet::Math::Vec3 | Position, range : Number = 18.0, delay : Time::Span | Number = 0.0, falloff : Falloff = Falloff.new) : self
      seconds = delay.is_a?(Time::Span) ? delay.total_seconds : delay.to_f64
      new(sound, Position.from(position), range.to_f64, seconds, falloff)
    end
  end

  # Returns `{gain, pan}` for a source at *position* heard by *listeners*:
  # the strongest listener's level, and stereo direction averaged by
  # audibility. Without listeners, returns `{0, 0}`. Pure math, so the World
  # thread can predict what the mixer thread will place.
  def self.mix_at(listeners : Enumerable(Listener), position : Position | Garnet::Math::Vec3, range : Number, falloff : Falloff = Falloff.new) : Tuple(Float32, Float32)
    position, range = Position.from(position), range.to_f64
    loudest = total = side = 0_f32
    listeners.each do |listener|
      gain, pan = listener.mix_at(position, range, falloff)
      loudest = {gain, loudest}.max
      total += gain
      side += gain * pan
    end
    {loudest, total > 0 ? side / total : 0_f32}
  end

  # Computes a Doppler pitch multiplier from relative listener/source positions
  # and velocities along the line of sight. Approaching sources raise pitch (> 1);
  # receding sources lower pitch (< 1).
  def self.doppler_pitch(listener_pos : Position | Garnet::Math::Vec3,
                         listener_vel : Position | Garnet::Math::Vec3,
                         source_pos : Position | Garnet::Math::Vec3,
                         source_vel : Position | Garnet::Math::Vec3, *,
                         speed_of_sound : Float64 = 343.0,
                         factor : Float64 = 1.0,
                         min_pitch : Float32 = 0.25_f32,
                         max_pitch : Float32 = 4.0_f32) : Float32
    lp, lv = Position.from(listener_pos), Position.from(listener_vel)
    sp, sv = Position.from(source_pos), Position.from(source_vel)
    dx, dy, dz = sp.x - lp.x, sp.y - lp.y, sp.z - lp.z
    dist = ::Math.hypot(::Math.hypot(dx, dy), dz)
    return 1_f32 if dist < 1e-6 || factor <= 0.0 || speed_of_sound <= 0.0
    nx, ny, nz = dx / dist, dy / dist, dz / dist
    # Positive radial velocity means moving away from the other party.
    v_listener = (lv.x * nx + lv.y * ny + lv.z * nz) * factor
    v_source = (sv.x * nx + sv.y * ny + sv.z * nz) * factor
    max_vel = speed_of_sound * 0.9
    v_listener = v_listener.clamp(-max_vel, max_vel)
    v_source = v_source.clamp(-max_vel, max_vel)
    ratio = (speed_of_sound + v_listener) / (speed_of_sound + v_source)
    ratio.to_f32.clamp(min_pitch, max_pitch)
  end

  # Converts an occlusion factor in `0.0..1.0` (0 = unobstructed, 1 = fully occluded)
  # into `{gain_scale, lowpass_cutoff_hz}` for pairing with a bus `BiquadFilter`.
  def self.occlusion_params(occlusion : Number, *,
                            min_cutoff_hz : Float64 = 450.0,
                            max_cutoff_hz : Float64 = 20_000.0,
                            min_gain : Float32 = 0.15_f32) : Tuple(Float32, Float64)
    occ = occlusion.to_f64.clamp(0.0, 1.0)
    gain = (1.0 - (1.0 - min_gain) * occ).to_f32
    cutoff = max_cutoff_hz * ((min_cutoff_hz / max_cutoff_hz) ** occ)
    {gain, cutoff}
  end

  # Coordinates accepted by spatial audio placement APIs.
  alias PositionLike = Position | Garnet::Math::Vec3

  # Places one-shots in shared stereo output. Changing listeners affects new
  # sounds; call `#place` to update playing ones.
  class SpatialMixer
    # The current listeners. Replace them with `#listeners=`.
    getter listeners = [] of Listener

    getter mixer : Mixer

    def initialize(@mixer)
    end

    @zones : ZonePlayback?
    @zone_buses : Hash(String, Bus)?

    # Supply the routes returned by config.apply_to(mixer) once. Future
    # listener changes update the environment on the mixer's owner thread.
    def bind_acoustics(config : MixerConfig, buses : Hash(String, Bus)) : Nil
      @zones = ZonePlayback.new(config)
      @zone_buses = buses
    end

    # Reuse listener storage. Only changed zone weights need a new mix.
    def listeners=(listeners : Enumerable(Listener)) : Nil
      unless listeners.is_a?(Reference) && listeners.same?(@listeners)
        @listeners.clear
        listeners.each { |listener| @listeners << listener }
      end
      if buses = @zone_buses
        @zones.try &.update(@listeners) { |snapshot, tween| @mixer.apply_snapshot(snapshot, buses, tween) }
      end
    end

    # Returns whether *voice* is still available for placement.
    def active?(voice : Voice) : Bool
      @mixer.active?(voice)
    end

    # Uses the strongest listener level and averages stereo direction by audibility.
    def mix_at(position : Position | Garnet::Math::Vec3, range : Number, falloff : Falloff = Falloff.new) : Tuple(Float32, Float32)
      Audio.mix_at(@listeners, position, range, falloff)
    end

    # Updates an active voice after moving its source or changing listeners.
    # Optionally applies Doppler pitch shifting (when *doppler* > 0 and velocities
    # are supplied) and per-voice low-pass occlusion muffling (*occlusion* in `0..1`).
    def place(voice : Voice, *, position : PositionLike, range : Number = 18.0, gain : Number = 1_f32,
              velocity : PositionLike? = nil,
              listener_velocity : PositionLike? = nil,
              doppler : Number = 0.0, base_pitch : Number = 1_f32,
              occlusion : Number? = nil, falloff : Falloff = Falloff.new) : Nil
      gain = gain.to_f32
      attenuation, pan = mix_at(position, range, falloff)
      @mixer.gain(voice, gain * attenuation)
      @mixer.pan(voice, pan)
      if doppler.to_f64 > 0.0 && (velocity || listener_velocity) && (listener = @listeners.first?)
        src_vel = velocity || Position.new(0.0, 0.0, 0.0)
        lis_vel = listener_velocity || Position.new(0.0, 0.0, 0.0)
        shift = Audio.doppler_pitch(listener.position, lis_vel, position, src_vel, factor: doppler.to_f64)
        @mixer.pitch(voice, (base_pitch.to_f32 * shift).clamp(0.05_f32, 8_f32))
      end
      if occ = occlusion
        @mixer.occlusion(voice, occ)
      end
    end

    # Plays *sound* placed at *position* for the current listeners.
    #
    # Returns `nil` when inaudible or no voice is free.
    def play(sound : Sound, *, position : PositionLike, range : Number = 18.0, bus : Bus = @mixer.master,
             gain : Number = 1_f32, pitch : Number = 1_f32, at : UInt64 = @mixer.sample_clock,
             velocity : PositionLike? = nil,
             listener_velocity : PositionLike? = nil,
             doppler : Number = 0.0, occlusion : Number? = nil, falloff : Falloff = Falloff.new, priority : Int32? = nil) : Voice?
      gain = gain.to_f32
      attenuation, pan = mix_at(position, range, falloff)
      return if attenuation.zero? || !@mixer.voice_available?
      effective_pitch = pitch.to_f32
      if doppler.to_f64 > 0.0 && (velocity || listener_velocity) && (listener = @listeners.first?)
        src_vel = velocity || Position.new(0.0, 0.0, 0.0)
        lis_vel = listener_velocity || Position.new(0.0, 0.0, 0.0)
        effective_pitch = (effective_pitch * Audio.doppler_pitch(listener.position, lis_vel, position, src_vel, factor: doppler.to_f64)).clamp(0.05_f32, 8_f32)
      end
      voice = @mixer.play(sound, bus: bus, gain: gain * attenuation, pitch: effective_pitch, pan: pan, at: at, priority: priority)
      if occ = occlusion
        @mixer.occlusion(voice, occ)
      end
      voice
    end

    # Plays louder cues first. Pass a lower voice limit for ambient layers.
    def play(cues : Enumerable(SpatialCue), *, bus : Bus = @mixer.master, gain raw_gain : Number = 1_f32,
             voice_limit : Int32 = Int32::MAX) : Nil
      gain = raw_gain.to_f32
      voices = cues.compact_map do |cue|
        raise ArgumentError.new("Expected a finite nonnegative cue delay") unless cue.delay.finite? && cue.delay >= 0
        attenuation, pan = mix_at(cue.position, cue.range, cue.falloff)
        {cue, attenuation, pan} if attenuation > 0.007_f32
      end.to_a
      scale = {1_f32, voices.sum(0_f32) { |_, attenuation, _| attenuation } / 1.6_f32}.max
      voices.sort_by! { |_, attenuation, _| -attenuation }
      voices.each do |cue, attenuation, pan|
        break unless @mixer.voice_count < voice_limit && @mixer.voice_available?
        at = @mixer.sample_clock + (cue.delay * @mixer.sample_rate).round.to_u64
        @mixer.play(cue.sound, bus: bus, gain: gain*attenuation/scale, pan: pan, at: at)
      end
    end
  end
end
