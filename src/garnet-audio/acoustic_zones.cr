module Garnet::Audio
  # A sphere or axis-aligned box in listener world coordinates, delegating
  # zone math to `Kino::Mixer::AcousticZone` while keeping `Position` coordinates.
  struct AcousticZone
    getter snapshot : String, center : Position, radius : Float64?, half_size : Position?
    getter fade : Float64, priority : Int32
    @inner : Kino::Mixer::AcousticZone

    def initialize(@snapshot, @center, *, @radius = nil, @half_size = nil, @fade = 0.0, @priority = 0)
      raise ArgumentError.new("Expected a finite zone center") unless @center.finite?
      if size = @half_size
        raise ArgumentError.new("Invalid box size") unless size.finite?
      end
      @inner = Kino::Mixer::AcousticZone.new(
        @snapshot,
        @center.to_kino_vec3,
        radius: @radius,
        half_size: @half_size.try(&.to_kino_vec3),
        fade: @fade,
        priority: @priority,
      )
    end

    def weight(point : Position) : Float64
      @inner.weight(point.to_kino_vec3)
    end

    protected def kino_zone : Kino::Mixer::AcousticZone
      @inner
    end

    def to_json_any : JSON::Any
      data = JSON.parse({snapshot: snapshot, center: [center.x, center.y, center.z], fade: fade, priority: priority}.to_json)
      if size = half_size
        data.as_h["half_size"] = JSON.parse([size.x, size.y, size.z].to_json)
      else
        data.as_h["radius"] = JSON::Any.new(radius.as(Float64))
      end
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      new(node["snapshot"].as_s, vector(node["center"]), radius: node["radius"]?.try { |radius| number(radius) },
        half_size: node["half_size"]?.try { |size| vector(size) }, fade: node["fade"]?.try { |fade| number(fade) } || 0.0,
        priority: node["priority"]?.try(&.as_i) || 0)
    rescue KeyError | TypeCastError | OverflowError
      raise ArgumentError.new("Invalid acoustic zone")
    end

    private def self.vector(node)
      values = node.as_a
      raise ArgumentError.new("Expected three zone coordinates") unless values.size == 3
      Position.new(number(values[0]), number(values[1]), number(values[2]))
    end

    private def self.number(value)
      value.as_f? || value.as_i64.to_f64
    end
  end

  # Priority-layered acoustic zone map delegating weight evaluation to
  # `Kino::Mixer::AcousticMap`.
  class AcousticMap
    getter outside : String, transition_ms : Float64
    @zones : Hash(String, AcousticZone)
    @inner : Kino::Mixer::AcousticMap

    def initialize(@outside, zones : Hash(String, AcousticZone), @transition_ms = 100.0)
      @zones = zones.dup
      @inner = Kino::Mixer::AcousticMap.new(@outside, @zones.transform_values(&.kino_zone), @transition_ms)
    end

    def zones
      @zones.dup
    end

    def validate(snapshots, buses)
      ([outside] + @zones.values.map(&.snapshot)).each do |key|
        snapshot = snapshots[key]? || raise ArgumentError.new("Missing acoustic snapshot #{key}")
        snapshot.bus_gains.each do |name, gain|
          raise ArgumentError.new("Unknown acoustic bus #{name}") unless name == "master" || buses.any?(&.name.==(name))
          raise ArgumentError.new("Invalid acoustic gain for #{name}") unless 0 <= gain <= 1
        end
      end
    end

    def weights(listeners : Enumerable(Listener), result = {} of String => Float64)
      kino_listeners = listeners.map do |listener|
        Kino::Mixer::Spatial::Listener.new(
          listener.position.to_kino_vec3,
          forward: Kino::Mixer::Vec3.new(0_f32, 0_f32, -1_f32),
          right: listener.right.to_kino_vec3,
        )
      end
      @inner.weights(kino_listeners, result)
    end

    def to_json_any
      JSON.parse({outside: outside, transition_ms: transition_ms, zones: @zones.transform_values(&.to_json_any)}.to_json)
    end

    def self.from_json_any(node : JSON::Any) : self
      time = node["transition_ms"]?
      duration = time ? (time.as_f? || time.as_i64.to_f64) : 100.0
      new(node["outside"].as_s, node["zones"].as_h.transform_values { |zone| AcousticZone.from_json_any(zone) }, duration)
    rescue KeyError | TypeCastError | OverflowError
      raise ArgumentError.new("Invalid acoustic map")
    end
  end

  # One per playback context. Skip repeated targets so a stationary listener
  # never restarts a running ramp.
  class ZonePlayback
    @previous = {} of String => Float64
    @current = {} of String => Float64
    @map : AcousticMap

    def initialize(@config : MixerConfig)
      @map = @config.acoustics || raise ArgumentError.new("No acoustic map configured")
    end

    def update(listeners : Enumerable(Listener), &)
      @map.weights(listeners, @current)
      return if @previous == @current
      yield @config.blend(@current), Tween.linear(@map.transition_ms / 1000.0)
      @previous, @current = @current, @previous
    end
  end
end
