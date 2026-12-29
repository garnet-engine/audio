module Garnet::Audio
  # A detector listens to the post-fader stereo peak of a separate bus.
  struct DuckConfig
    getter source : String, threshold_db : Float64, depth_db : Float64, attack_ms : Float64, release_ms : Float64

    def initialize(@source : String, @threshold_db = -36.0, @depth_db = 12.0, @attack_ms = 10.0, @release_ms = 250.0)
      raise ArgumentError.new("Choose a sidechain source") if @source.strip.empty?
      raise ArgumentError.new("Threshold must be -96..0 dB") unless (-96.0..0.0).includes?(@threshold_db)
      raise ArgumentError.new("Ducking depth must be 0..96 dB") unless (0.0..96.0).includes?(@depth_db)
      unless (0.0..60000.0).includes?(@attack_ms) && (0.0..60000.0).includes?(@release_ms)
        raise ArgumentError.new("Attack and release must be 0..60000 ms")
      end
    end

    def to_json_any : JSON::Any
      JSON.parse({source: source, threshold_db: threshold_db, depth_db: depth_db, attack_ms: attack_ms, release_ms: release_ms}.to_json)
    end

    def self.from_json_any(node : JSON::Any) : self
      new(node["source"].as_s, number(node, "threshold_db", -36.0), number(node, "depth_db", 12.0),
        number(node, "attack_ms", 10.0), number(node, "release_ms", 250.0))
    end

    private def self.number(node, key, default)
      value = node[key]? || return default
      value.as_f? || value.as_i64?.try(&.to_f64) || raise ArgumentError.new("#{key} must be numeric")
    end
  end

  # A continuous game control with authored endpoints and a smoothing time.
  struct MixParameter
    getter from : String, to : String, transition_ms : Float64

    def initialize(@from : String, @to : String, @transition_ms = 250.0)
      raise ArgumentError.new("Transition must be 0..60000 ms") unless (0.0..60000.0).includes?(@transition_ms)
    end

    def tween
      Tween.linear(transition_ms / 1000.0)
    end

    def to_json_any : JSON::Any
      JSON.parse({from: from, to: to, transition_ms: transition_ms}.to_json)
    end

    def self.from_json_any(node : JSON::Any) : self
      time = node["transition_ms"]?
      duration = time ? (time.as_f? || time.as_i64.to_f64) : 250.0
      new(node["from"].as_s, node["to"].as_s, duration)
    end
  end

  class MixerConfig
    # Normalize arbitrary nonnegative weights. Missing endpoints use the
    # authored gain. Buses untouched by all snapshots keep their automation.
    def blend(weights : Hash(String, Float64)) : MixerSnapshot
      total = 0.0
      targets = Set(String).new
      weights.each do |name, weight|
        raise ArgumentError.new("Expected finite, nonnegative snapshot weights") unless weight.finite? && weight >= 0
        snapshot = @snapshots[name]? || raise ArgumentError.new("Unknown snapshot #{name}")
        targets.concat(snapshot.bus_gains.keys)
        total += weight
      end
      raise ArgumentError.new("Expected a positive finite total weight") unless total.finite? && total > 0
      base = @buses.to_h { |bus| {bus.name, bus.gain} }
      base["master"] = @master_gain
      gains = {} of String => Float32
      targets.each do |name|
        default = base[name]? || raise ArgumentError.new("Unknown snapshot bus #{name}")
        gains[name] = weights.sum do |key, weight|
          (weight / total) * (@snapshots[key].bus_gains[name]? || default)
        end.to_f32
      end
      MixerSnapshot.new("Blend", gains)
    end

    def parameter_snapshot(name : String, value : Number) : MixerSnapshot
      amount = value.to_f64
      raise ArgumentError.new("Mix parameter value must be 0..1") unless (0.0..1.0).includes?(amount)
      parameter = @parameters[name]? || raise ArgumentError.new("Unknown mix parameter #{name}")
      blend({parameter.from => 1.0 - amount, parameter.to => amount})
    end

    private def check_parameters
      @parameters.each do |name, parameter|
        raise ArgumentError.new("Mix parameters need a name") if name.strip.empty?
        raise ArgumentError.new("Choose distinct snapshot endpoints") if parameter.from == parameter.to
        {parameter.from, parameter.to}.each do |key|
          raise ArgumentError.new("Parameter #{name} references missing snapshot #{key}") unless @snapshots.has_key?(key)
        end
      end
    end
  end
end
