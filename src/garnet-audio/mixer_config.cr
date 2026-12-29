require "json"
require "./dsp"
require "./dsp_advanced"
require "./mix_automation"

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
      build_core_effect || build_advanced_effect || raise ArgumentError.new("Unknown audio effect type #{type}")
    end

    private def build_core_effect : Effect?
      case type
      when "biquad"
        mode = parse_biquad_mode(str("mode", "low_pass"))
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
      when "distortion"
        kind = parse_distortion_kind(str("kind", "soft_clip"))
        DistortionEffect.new(kind, num("drive", 2.0), num("mix", 1.0), num("bit_depth", 8.0).round.to_i)
      when "eq"
        EQFilter.new(num("low_gain_db", 0.0), num("mid_gain_db", 0.0), num("high_gain_db", 0.0),
          low_freq_hz: num("low_freq_hz", 120.0), mid_freq_hz: num("mid_freq_hz", 1000.0),
          high_freq_hz: num("high_freq_hz", 6000.0), low_q: num("low_q", 0.70710678),
          mid_q: num("mid_q", 1.0), high_q: num("high_q", 0.70710678))
      when "panning"
        PanningControl.new(num("pan", 0.0), smoothing_seconds: num("smoothing_seconds", 0.005))
      when "volume"
        VolumeControl.new(num("gain", 1.0), smoothing_seconds: num("smoothing_seconds", 0.005))
      end
    end

    private def build_advanced_effect : Effect?
      case type
      when "lookahead_compressor"
        LookaheadCompressor.new(num("threshold_db", -12.0), num("ratio", 4.0),
          knee_db: num("knee_db", 6.0), attack_ms: num("attack_ms", 3.0),
          release_ms: num("release_ms", 80.0), lookahead_ms: num("lookahead_ms", 6.0),
          makeup_db: num("makeup_db", 0.0))
      when "lookahead_limiter"
        LookaheadCompressor.limiter(ceiling_db: num("ceiling_db", -1.0), knee_db: num("knee_db", 0.0),
          release_ms: num("release_ms", 40.0), lookahead_ms: num("lookahead_ms", 6.0))
      when "waveshaper"
        oversample = parse_oversample(str("oversample", "x2"))
        WaveShaperEffect.tanh(num("drive", 4.0), oversample: oversample, mix: num("mix", 1.0))
      when "hrtf_panner"
        HrtfPanner.new(num("azimuth", 0.0), num("elevation", 0.0), num("distance_gain", 1.0))
      when "spectrum_analyzer"
        SpectrumAnalyzer.new(num("fft_size", 1024.0).round.to_i,
          min_decibels: num("min_decibels", -100.0), max_decibels: num("max_decibels", -30.0),
          smoothing: num("smoothing", 0.8))
      when "convolution_reverb"
        ConvolutionReverb.synthetic(num("duration_seconds", 0.6), decay: num("decay", 3.5),
          sample_rate: num("sample_rate", SAMPLE_RATE.to_f64).round.to_i, mix: num("mix", 0.35))
      end
    end

    private def parse_biquad_mode(name : String) : BiquadFilter::Mode
      BiquadFilter::Mode.parse?(name) || raise ArgumentError.new("Unknown biquad mode #{name}")
    end

    private def parse_distortion_kind(name : String) : DistortionKind
      DistortionKind.parse?(name) || raise ArgumentError.new("Unknown distortion kind #{name}")
    end

    private def parse_oversample(name : String) : WaveShaperEffect::Oversample
      WaveShaperEffect::Oversample.parse?(name) || raise ArgumentError.new("Unknown waveshaper oversample #{name}")
    end

    private def str(key : String, default : String) : String
      params[key]?.try(&.as_s?) || default
    end

    private def num(key : String, default : Float64) : Float64
      params[key]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || default
    end
  end

  # Serializable auxiliary bus send route in `.mixer.json`.
  record SendConfig, target : String, gain : Float32 = 1.0_f32, pre_fader : Bool = false do
    def to_json_any : JSON::Any
      JSON::Any.new({
        "target"    => JSON::Any.new(target),
        "gain"      => JSON::Any.new(gain.to_f64),
        "pre_fader" => JSON::Any.new(pre_fader),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("SendConfig must be an object")
      target = obj["target"]?.try(&.as_s?) || raise ArgumentError.new("SendConfig requires target")
      gain = (obj["gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      raise ArgumentError.new("Send gain for #{target} must be in 0..1") unless (0_f32..1_f32).includes?(gain)
      pre_fader = obj["pre_fader"]?.try(&.as_bool?) || false
      new(target, gain, pre_fader)
    end
  end

  # Serializable bus strip in `.mixer.json`.
  record BusConfig, name : String, parent : String = "master", gain : Float32 = 1.0_f32,
    effects : Array(EffectConfig) = [] of EffectConfig,
    sends : Array(SendConfig) = [] of SendConfig, duck : DuckConfig? = nil do
    def to_json_any : JSON::Any
      data = {
        "name"    => JSON::Any.new(name),
        "parent"  => JSON::Any.new(parent),
        "gain"    => JSON::Any.new(gain.to_f64),
        "effects" => JSON::Any.new(effects.map(&.to_json_any)),
      }
      duck.try { |config| data["duck"] = config.to_json_any }
      data["sends"] = JSON::Any.new(sends.map(&.to_json_any)) unless sends.empty?
      JSON::Any.new(data)
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("BusConfig must be an object")
      name = obj["name"]?.try(&.as_s?) || raise ArgumentError.new("BusConfig requires name")
      parent = obj["parent"]?.try(&.as_s?) || "master"
      gain = (obj["gain"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0).to_f32
      effects = (obj["effects"]?.try(&.as_a?) || [] of JSON::Any).map { |item| EffectConfig.from_json_any(item) }
      sends = (obj["sends"]?.try(&.as_a?) || [] of JSON::Any).map { |item| SendConfig.from_json_any(item) }
      new(name, parent, gain, effects, sends, obj["duck"]?.try { |config| DuckConfig.from_json_any(config) })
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

  # Versioned `.mixer.json` asset defining mixer buses, DSP insert racks, aux
  # sends, and named snapshots.
  class MixerConfig
    VERSION = 1

    getter master_gain : Float32
    getter master_effects : Array(EffectConfig)
    getter buses : Array(BusConfig)
    getter snapshots : Hash(String, MixerSnapshot)
    getter parameters : Hash(String, MixParameter)

    def initialize(@master_gain : Float32 = 1.0_f32,
                   @master_effects : Array(EffectConfig) = [] of EffectConfig,
                   @buses : Array(BusConfig) = [] of BusConfig,
                   @snapshots : Hash(String, MixerSnapshot) = {} of String => MixerSnapshot,
                   @parameters : Hash(String, MixParameter) = {} of String => MixParameter)
      check_parameters
      raise ArgumentError.new("Master gain must be in 0..1") unless (0_f32..1_f32).includes?(@master_gain)
      seen = Set{"master"}
      @buses.each do |bus|
        raise ArgumentError.new("Duplicate bus #{bus.name}") unless seen.add?(bus.name)
        raise ArgumentError.new("Bus #{bus.name} gain must be in 0..1") unless (0_f32..1_f32).includes?(bus.gain)
      end
    end

    # Builds the buses, DSP effect racks, and aux sends on *mixer*, returning `{name => Bus}`.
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

      @buses.each do |cfg|
        source = map[cfg.name]
        if duck = cfg.duck
          detector = map[duck.source]? || raise ArgumentError.new("Bus #{cfg.name} references missing sidechain #{duck.source}")
          mixer.set_duck(source, detector, duck)
        end
        cfg.sends.each do |send_cfg|
          target = map[send_cfg.target]? ||
                   raise ArgumentError.new("Bus #{cfg.name} send references unknown target #{send_cfg.target}")
          mixer.add_send(source, target, send_cfg.gain, pre_fader: send_cfg.pre_fader)
        end
      end
      map
    end

    def to_json_any : JSON::Any
      snaps = {} of String => JSON::Any
      @snapshots.each { |name, snap| snaps[name] = snap.to_json_any }
      result = JSON::Any.new({
        "version"        => JSON::Any.new(VERSION.to_i64),
        "master_gain"    => JSON::Any.new(@master_gain.to_f64),
        "master_effects" => JSON::Any.new(@master_effects.map(&.to_json_any)),
        "buses"          => JSON::Any.new(@buses.map(&.to_json_any)),
        "snapshots"      => JSON::Any.new(snaps),
      })
      result.as_h["parameters"] = JSON::Any.new(@parameters.transform_values(&.to_json_any)) unless @parameters.empty?
      result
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
      parameters = {} of String => MixParameter
      obj["parameters"]?.try &.as_h.each { |name, raw| parameters[name] = MixParameter.from_json_any(raw) }
      new(master_gain, master_fx, buses, snapshots, parameters)
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end
