module Garnet::Audio
  # A sphere or axis-aligned box in listener world coordinates. The edge
  # band is measured inward, so adjacent rooms never leak across the wall.
  struct AcousticZone
    getter snapshot : String, center : Position, radius : Float64?, half_size : Position?
    getter fade : Float64, priority : Int32

    def initialize(@snapshot, @center, *, @radius = nil, @half_size = nil, @fade = 0.0, @priority = 0)
      raise ArgumentError.new("Expected a finite zone center") unless center.finite?
      raise ArgumentError.new("Choose exactly one of radius and half_size") if radius.nil? == half_size.nil?
      extent = radius || begin
        size = half_size || raise ArgumentError.new("Expected zone dimensions")
        raise ArgumentError.new("Invalid box size") unless size.finite?
        {size.x, size.y, size.z}.min
      end
      raise ArgumentError.new("Expected positive zone dimensions") unless extent.finite? && extent > 0
      raise ArgumentError.new("Zone fade must fit inside the zone") unless 0 <= fade <= extent
    end

    def weight(point : Position) : Float64
      x, y, z = (point.x - center.x).abs, (point.y - center.y).abs, (point.z - center.z).abs
      depth = if size = half_size
                {size.x - x, size.y - y, size.z - z}.min
              else
                radius.as(Float64) - ::Math.hypot(::Math.hypot(x, y), z)
              end
      return 0.0 if depth < 0
      return 1.0 if depth >= fade
      depth / fade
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

  class AcousticMap
    getter outside : String, transition_ms : Float64
    @zones : Hash(String, AcousticZone)
    @layers : Array(Array(AcousticZone))

    def initialize(@outside, zones : Hash(String, AcousticZone), @transition_ms = 100.0)
      raise ArgumentError.new("Zone transition must be 0..60000 ms") unless 0 <= transition_ms <= 60000
      raise ArgumentError.new("Name each acoustic zone") if zones.keys.any?(&.strip.empty?)
      @zones = zones.dup
      @layers = @zones.values.group_by(&.priority).to_a.sort_by(&.first).reverse!.map(&.last)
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

    # Keep zero weights so leaving a partial snapshot restores every control
    # it touched, while unrelated automation remains independent.
    def weights(listeners : Enumerable(Listener), result = {} of String => Float64)
      result.clear
      result[outside] = 0.0
      @zones.each_value { |zone| result[zone.snapshot] = 0.0 }
      count = 0
      listeners.each do |listener|
        accumulate(result, listener.position)
        count += 1
      end
      result[outside] = 1.0 if count.zero?
      result.transform_values! { |weight| weight / count } if count > 1
      result
    end

    private def accumulate(result, position)
      remaining = 1.0
      @layers.each do |layer|
        total = layer.sum(0.0, &.weight(position))
        next if total.zero?
        scale = remaining / {1.0, total}.max
        layer.each { |zone| result[zone.snapshot] += scale * zone.weight(position) }
        return if total >= 1.0
        remaining *= 1.0 - total
      end
      result[outside] += remaining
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
