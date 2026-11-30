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
    def mix_at(source : Position | Garnet::Math::Vec3, range : Number) : Tuple(Float32, Float32)
      source, range = Position.from(source), range.to_f64
      raise ArgumentError.new("Expected a finite source and positive range") unless source.finite? && range.finite? && range > 0
      dx, dy, dz = source.x - position.x, source.y - position.y, source.z - position.z
      distance = ::Math.hypot(::Math.hypot(dx, dy), dz)
      gain = (1 - distance / range).clamp(0.0, 1.0)**2
      return {0_f32, 0_f32} if gain.zero?
      pan = 0.88 * (dx*right.x + dy*right.y + dz*right.z) / {1.0, distance}.max
      {gain.to_f32, pan.to_f32.clamp(-1_f32, 1_f32)}
    end
  end

  # A one-shot for `SpatialMixer#play(cues)`. *delay* is in seconds.
  record SpatialCue, sound : Sound, position : Position, range : Float64 = 18.0, delay : Float64 = 0.0 do
    # Creates a cue from an engine vector, any numeric range and a `Time::Span` or seconds delay.
    def self.new(sound : Sound, position : Garnet::Math::Vec3 | Position, range : Number = 18.0, delay : Time::Span | Number = 0.0) : self
      seconds = delay.is_a?(Time::Span) ? delay.total_seconds : delay.to_f64
      new(sound, Position.from(position), range.to_f64, seconds)
    end
  end

  # Returns `{gain, pan}` for a source at *position* heard by *listeners*:
  # the strongest listener's level, and stereo direction averaged by
  # audibility. Without listeners, returns `{0, 0}`. Pure math, so the World
  # thread can predict what the mixer thread will place.
  def self.mix_at(listeners : Enumerable(Listener), position : Position | Garnet::Math::Vec3, range : Number) : Tuple(Float32, Float32)
    position, range = Position.from(position), range.to_f64
    loudest = total = side = 0_f32
    listeners.each do |listener|
      gain, pan = listener.mix_at(position, range)
      loudest = {gain, loudest}.max
      total += gain
      side += gain * pan
    end
    {loudest, total > 0 ? side / total : 0_f32}
  end

  # Places one-shots in shared stereo output. Changing listeners affects new
  # sounds; call `#place` to update playing ones.
  class SpatialMixer
    # The current listeners. Replace them with `#listeners=`.
    getter listeners = [] of Listener

    getter mixer : Mixer

    def initialize(@mixer)
    end

    # Copies *listeners*. Reuses the previous storage, so a steady listener
    # count doesn't allocate.
    def listeners=(listeners : Enumerable(Listener)) : Nil
      return if listeners.is_a?(Reference) && listeners.same?(@listeners)
      @listeners.clear
      listeners.each { |listener| @listeners << listener }
    end

    # Returns whether *voice* is still available for placement.
    def active?(voice : Voice) : Bool
      @mixer.active?(voice)
    end

    # Uses the strongest listener level and averages stereo direction by audibility.
    def mix_at(position : Position | Garnet::Math::Vec3, range : Number) : Tuple(Float32, Float32)
      Audio.mix_at(@listeners, position, range)
    end

    # Updates an active voice after moving its source or changing listeners.
    def place(voice : Voice, *, position : Position | Garnet::Math::Vec3, range : Number = 18.0, gain : Number = 1_f32) : Nil
      gain = gain.to_f32
      attenuation, pan = mix_at(position, range)
      @mixer.gain(voice, gain * attenuation)
      @mixer.pan(voice, pan)
    end

    # Plays *sound* placed at *position* for the current listeners.
    #
    # Returns `nil` when inaudible or no voice is free.
    def play(sound : Sound, *, position : Position | Garnet::Math::Vec3, range : Number = 18.0, bus : Bus = @mixer.master,
             gain : Number = 1_f32, at : UInt64 = @mixer.sample_clock) : Voice?
      gain = gain.to_f32
      attenuation, pan = mix_at(position, range)
      return if attenuation.zero? || !@mixer.voice_available?
      @mixer.play(sound, bus: bus, gain: gain * attenuation, pan: pan, at: at)
    end

    # Plays louder cues first. Pass a lower voice limit for ambient layers.
    def play(cues : Enumerable(SpatialCue), *, bus : Bus = @mixer.master, gain raw_gain : Number = 1_f32,
             voice_limit : Int32 = Int32::MAX) : Nil
      gain = raw_gain.to_f32
      voices = cues.compact_map do |cue|
        raise ArgumentError.new("Expected a finite nonnegative cue delay") unless cue.delay.finite? && cue.delay >= 0
        attenuation, pan = mix_at(cue.position, cue.range)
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
