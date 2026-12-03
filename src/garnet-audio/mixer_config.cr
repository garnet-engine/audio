require "json"
require "./dsp"

module Garnet::Audio
  # Serializable DSP effect insert entry in `.mixer.json`.
  record EffectConfig, type : String, params : Hash(String, JSON::Any) = {} of String => JSON::Any,
    bypassed : Bool = false do
    def instantiate : Effect
      effect = build_effect
      effect.bypassed = bypassed
      effect
    end

    def to_json_any : JSON::Any
      JSON::Any.new({
        "type"     => JSON::Any.new(type),
        "bypassed" => JSON::Any.new(bypassed),
        "params"   => JSON::Any.new(params),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("EffectConfig must be an object")
      type = obj["type"]?.try(&.as_s?) || raise ArgumentError.new("EffectConfig requires type")
      bypassed = obj["bypassed"]?.try(&.as_bool?) || false
      params = obj["params"]?.try(&.as_h?) || {} of String => JSON::Any
      new(type, params, bypassed)
    end

    private def build_effect : Effect
      case type
      when "biquad"
        mode = parse_biquad_mode(params["mode"]?.try(&.as_s?) || "low_pass")
        BiquadFilter.new(mode, num("cutoff_hz", 1000.0), num("q", 0.7071), num("gain_db", 0.0))
      when "compressor"
        Compressor.new(num("threshold_db", -12.0), num("ratio", 4.0), num("attack_ms", 5.0),
          num("release_ms", 80.0), num("makeup_db", 0.0))
      when "limiter"
        Compressor.limiter(ceiling_db: num("ceiling_db", -1.0), release_ms: num("release_ms", 40.0))
      when "delay"
        DelayEffect.new(num("delay_seconds", 0.25), num("feedback", 0.35).to_f32,
          num("mix", 0.3).to_f32, num("damping", 0.2).to_f32)
      when "reverb"
        ReverbEffect.new(num("room_size", 0.6).to_f32, num("damping", 0.4).to_f32, num("mix", 0.25).to_f32)
      else
        raise ArgumentError.new("Unknown audio effect type #{type}")
      end
    end

    private def parse_biquad_mode(name : String) : BiquadFilter::Mode
      BiquadFilter::Mode.parse?(name) || raise ArgumentError.new("Unknown biquad mode #{name}")
    end

    private def num(key : String, default : Float64) : Float64
      params[key]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || default
    end
  end

  # Serializable bus strip in `.mixer.json`.
  record BusConfig, name : String, parent : String = "master", gain : Float32 = 1.0_f32,
    effects : Array(EffectConfig) = [] of EffectConfig do
    def to_json_any : JSON::Any
      JSON::Any.new({
        "name"    => JSON::Any.new(name),
        "parent"  => JSON::Any.new(parent),
        "gain"    => JSON::Any.new(gain.to_f64),
        "effects" => JSON::Any.new(effects.map(&.to_json_any)),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("BusConfig must be an object")
      name = obj["name"]?.try(&.as_s?) || raise ArgumentError.new("BusConfig requires name")
      parent = obj["parent"]?.try(&.as_s?) || "master"
      gain = (obj["gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      effects = (obj["effects"]?.try(&.as_a?) || [] of JSON::Any).map { |item| EffectConfig.from_json_any(item) }
      new(name, parent, gain, effects)
    end
  end

  # Named mixer snapshot mapping bus names to target gains (`0.0..1.0`).
  record MixerSnapshot, name : String, bus_gains : Hash(String, Float32) do
    def to_json_any : JSON::Any
      gains = {} of String => JSON::Any
      bus_gains.each { |bus_name, val| gains[bus_name] = JSON::Any.new(val.to_f64) }
      JSON::Any.new({
        "name"      => JSON::Any.new(name),
        "bus_gains" => JSON::Any.new(gains),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("MixerSnapshot must be an object")
      name = obj["name"]?.try(&.as_s?) || raise ArgumentError.new("MixerSnapshot requires name")
      raw = obj["bus_gains"]?.try(&.as_h?) || {} of String => JSON::Any
      gains = {} of String => Float32
      raw.each do |bus_name, val|
        gain = (val.as_f? || val.as_i64?.try(&.to_f64) || raise ArgumentError.new("Snapshot gain must be numeric")).to_f32
        raise ArgumentError.new("Snapshot gain for #{bus_name} must be in 0..1") unless (0_f32..1_f32).includes?(gain)
        gains[bus_name] = gain
      end
      new(name, gains)
    end
  end

  # Versioned `.mixer.json` asset defining mixer buses, DSP insert racks, and
  # named snapshots.
  class MixerConfig
    VERSION = 1

    getter master_gain : Float32
    getter master_effects : Array(EffectConfig)
    getter buses : Array(BusConfig)
    getter snapshots : Hash(String, MixerSnapshot)

    def initialize(@master_gain : Float32 = 1.0_f32,
                   @master_effects : Array(EffectConfig) = [] of EffectConfig,
                   @buses : Array(BusConfig) = [] of BusConfig,
                   @snapshots : Hash(String, MixerSnapshot) = {} of String => MixerSnapshot)
      raise ArgumentError.new("Master gain must be in 0..1") unless (0_f32..1_f32).includes?(@master_gain)
      seen = Set{"master"}
      @buses.each do |bus|
        raise ArgumentError.new("Duplicate bus #{bus.name}") unless seen.add?(bus.name)
        raise ArgumentError.new("Bus #{bus.name} gain must be in 0..1") unless (0_f32..1_f32).includes?(bus.gain)
      end
    end

    # Builds the buses and DSP effect racks on *mixer*, returning `{name => Bus}`.
    def apply_to(mixer : Mixer) : Hash(String, Bus)
      map = {"master" => mixer.master}
      mixer.gain(mixer.master, @master_gain)
      mixer.clear_effects(mixer.master)
      @master_effects.each { |cfg| mixer.add_effect(mixer.master, cfg.instantiate) }

      @buses.each do |cfg|
        parent = map[cfg.parent]? || raise ArgumentError.new("Bus #{cfg.name} references unknown parent #{cfg.parent}")
        bus = mixer.bus(parent, cfg.gain)
        cfg.effects.each { |effect| mixer.add_effect(bus, effect.instantiate) }
        map[cfg.name] = bus
      end
      map
    end

    def to_json_any : JSON::Any
      snaps = {} of String => JSON::Any
      @snapshots.each { |name, snap| snaps[name] = snap.to_json_any }
      JSON::Any.new({
        "version"        => JSON::Any.new(VERSION.to_i64),
        "master_gain"    => JSON::Any.new(@master_gain.to_f64),
        "master_effects" => JSON::Any.new(@master_effects.map(&.to_json_any)),
        "buses"          => JSON::Any.new(@buses.map(&.to_json_any)),
        "snapshots"      => JSON::Any.new(snaps),
      })
    end

    def to_json : String
      to_json_any.to_pretty_json + "\n"
    end

    def self.from_json(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? JSON.parse(source) : source
      obj = tree.as_h? || raise ArgumentError.new("MixerConfig must be a JSON object")
      ver = obj["version"]?.try(&.as_i?) || raise ArgumentError.new("MixerConfig requires version")
      raise ArgumentError.new("Unsupported MixerConfig version #{ver}") unless ver == VERSION
      master_gain = (obj["master_gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      master_fx = (obj["master_effects"]?.try(&.as_a?) || [] of JSON::Any).map { |item| EffectConfig.from_json_any(item) }
      buses = (obj["buses"]?.try(&.as_a?) || [] of JSON::Any).map { |item| BusConfig.from_json_any(item) }
      snapshots = {} of String => MixerSnapshot
      if raw_snaps = obj["snapshots"]?.try(&.as_h?)
        raw_snaps.each { |name, val| snapshots[name] = MixerSnapshot.from_json_any(val) }
      end
      new(master_gain, master_fx, buses, snapshots)
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end
