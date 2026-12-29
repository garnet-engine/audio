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
    CURVES = {"linear" => Easing.linear, "smooth" => Easing.smooth_step,
              "ease_in" => Easing.in_powi(2), "ease_out" => Easing.out_powi(2)}
    getter from : String, to : String, transition_ms : Float64, curve : String

    def initialize(@from : String, @to : String, @transition_ms = 250.0, @curve = "linear")
      raise ArgumentError.new("Unknown transition curve #{@curve}") unless CURVES.has_key?(@curve)
      raise ArgumentError.new("Transition must be 0..60000 ms") unless (0.0..60000.0).includes?(@transition_ms)
    end

    def tween
      Tween.new(duration: transition_ms / 1000.0, easing: CURVES[curve])
    end

    def to_json_any : JSON::Any
      JSON.parse({from: from, to: to, transition_ms: transition_ms, curve: curve}.to_json)
    end

    def self.from_json_any(node : JSON::Any) : self
      time = node["transition_ms"]?
      duration = time ? (time.as_f? || time.as_i64.to_f64) : 250.0
      new(node["from"].as_s, node["to"].as_s, duration, node["curve"]?.try(&.as_s) || "linear")
    end
  end

  class MixerConfig
    def capture_snapshot(name : String) : MixerSnapshot
      snap = MixerSnapshot.new(name, {"master" => @master_gain})
      capture_rack(snap, "master", @master_effects)
      @buses.each do |bus|
        snap.bus_gains[bus.name] = bus.gain
        bus.sends.each { |route| snap.sends[SendTarget.new(bus.name, route.target)] = route.gain }
        capture_rack(snap, bus.name, bus.effects)
      end
      snap
    end

    private def capture_rack(snap, bus, effects)
      effects.each_with_index do |effect, index|
        effect.each_control do |param, value, _, _|
          snap.inserts[InsertTarget.new(bus, index, effect.type, param)] = value
        end
      end
    end

    def validate_controls(snapshot)
      snapshot.curves.each_key do |key|
        captured = case key
                   in String       then snapshot.bus_gains.has_key?(key) && (key == "master" || @buses.any?(&.name.==(key)))
                   in SendTarget   then snapshot.sends.has_key?(key)
                   in InsertTarget then snapshot.inserts.has_key?(key)
                   end
        raise ArgumentError.new("Curve requires a captured mixer control") unless captured
      end
      snapshot.sends.each do |key, value|
        strip = @buses.find { |bus| bus.name == key.bus }
        unless strip && strip.sends.any? { |route| route.target == key.target } && (0..1).includes?(value)
          raise ArgumentError.new("Invalid snapshot send #{key.bus} to #{key.target}")
        end
      end
      snapshot.inserts.each do |key, value|
        rack = key.bus == "master" ? @master_effects : @buses.find { |bus| bus.name == key.bus }.try(&.effects)
        if key.index < 0 || rack.try(&.[key.index]?).try(&.type) != key.type
          raise ArgumentError.new("Invalid snapshot insert on #{key.bus}")
        end
        EffectConfig.check_control(key, value)
      end
    end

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
      base = capture_snapshot("Base")
      gains = {} of String => Float32
      targets.each do |name|
        default = base.bus_gains[name]? || raise ArgumentError.new("Unknown snapshot bus #{name}")
        gains[name] = weights.sum do |key, weight|
          (weight / total) * (@snapshots[key].bus_gains[name]? || default)
        end.to_f32
      end
      mixed = MixerSnapshot.new("Blend", gains)
      blend_controls(weights, total, base.sends, mixed.sends, &.sends)
      blend_controls(weights, total, base.inserts, mixed.inserts, &.inserts)
      blend_curves(weights, total, mixed)
      mixed
    end

    # Cubic control points combine linearly. Fold them once per mix change,
    # leaving any weight without an override to the transition's easing.
    private def blend_curves(weights, total, mixed)
      return if weights.each_key.all? { |name| @snapshots[name].curves.empty? }
      weights.each do |name, weight|
        if weight == total
          mixed.curves.merge!(@snapshots[name].curves)
          return
        end
      end
      keys = Set(MixTarget).new
      weights.each_key { |name| @snapshots[name].curves.each_key { |key| keys << key } }
      keys.each do |key|
        early = late = influence = 0.0
        weights.each do |name, weight|
          curve = @snapshots[name].curves[key]? || next
          amount = weight / total * curve.influence
          early += amount * curve.early
          late += amount * curve.late
          influence += amount
        end
        next if influence.zero?
        mixed.curves[key] = MixCurve.new(early / influence, late / influence, influence.clamp(0.0, 1.0))
      end
    end

    private def blend_controls(weights, total, defaults, result : Hash(T, V), &) forall T, V
      defaults.each do |key, fallback|
        touched = false
        low, high = Float64::INFINITY, -Float64::INFINITY
        value = weights.sum do |name, weight|
          control = (yield @snapshots[name])[key]?
          touched = true if control
          point = (control || fallback).to_f64
          low = point if point < low
          high = point if point > high
          (weight / total) * point
        end
        result[key] = V.new(value.clamp(low, high)) if touched
      end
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
