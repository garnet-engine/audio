require "json"
require "./dsp"
require "./dsp_advanced"
require "./snapshot_controls"
require "./mix_automation"
require "./acoustic_zones"

module Garnet::Audio
  # Serializable DSP effect insert entry in `.mixer.json`.
  record EffectConfig, type : String, params : Hash(String, JSON::Any) = {} of String => JSON::Any,
    bypassed : Bool = false do
    # Each control carries the runtime default and the useful editing range.
    CONTROLS = {
      "reverb" => [{"mix", 0.25, 0.0, 1.0}, {"room_size", 0.6, 0.0, 1.0}, {"damping", 0.4, 0.0, 1.0}],
      "delay"  => [{"mix", 0.3, 0.0, 1.0}, {"delay_seconds", 0.25, 0.01, 5.0}, {"feedback", 0.35, 0.0, 0.99}, {"damping", 0.2, 0.0, 1.0}],
      "eq"     => [{"low_gain_db", 0.0, -18.0, 18.0}, {"mid_gain_db", 0.0, -18.0, 18.0}, {"high_gain_db", 0.0, -18.0, 18.0},
               {"low_freq_hz", 120.0, 30.0, 500.0}, {"mid_freq_hz", 1000.0, 120.0, 8000.0}, {"high_freq_hz", 6000.0, 1000.0, 20000.0},
               {"low_q", 0.70710678, 0.1, 10.0}, {"mid_q", 1.0, 0.1, 10.0}, {"high_q", 0.70710678, 0.1, 10.0}],
      "biquad"               => [{"cutoff_hz", 1000.0, 30.0, 20000.0}, {"q", 0.7071, 0.1, 12.0}, {"gain_db", 0.0, -24.0, 24.0}],
      "compressor"           => [{"threshold_db", -12.0, -60.0, 0.0}, {"ratio", 4.0, 1.0, 20.0}, {"attack_ms", 5.0, 0.1, 100.0}, {"release_ms", 80.0, 1.0, 1000.0}, {"makeup_db", 0.0, -12.0, 24.0}],
      "limiter"              => [{"ceiling_db", -1.0, -24.0, 0.0}, {"release_ms", 40.0, 1.0, 500.0}],
      "distortion"           => [{"drive", 2.0, 1.0, 12.0}, {"mix", 1.0, 0.0, 1.0}, {"bit_depth", 8.0, 1.0, 24.0}],
      "panning"              => [{"pan", 0.0, -1.0, 1.0}, {"smoothing_seconds", 0.005, 0.0, 1.0}],
      "volume"               => [{"gain", 1.0, 0.0, 1.0}, {"smoothing_seconds", 0.005, 0.0, 1.0}],
      "waveshaper"           => [{"mix", 1.0, 0.0, 1.0}, {"drive", 4.0, 1.0, 16.0}],
      "lookahead_compressor" => [{"threshold_db", -12.0, -60.0, 0.0}, {"ratio", 4.0, 1.0, 20.0}, {"attack_ms", 3.0, 0.1, 100.0},
                                 {"release_ms", 80.0, 1.0, 1000.0}, {"knee_db", 6.0, 0.0, 24.0}, {"lookahead_ms", 6.0, 0.0, 20.0}, {"makeup_db", 0.0, -12.0, 24.0}],
      "lookahead_limiter"  => [{"ceiling_db", -1.0, -24.0, 0.0}, {"knee_db", 0.0, 0.0, 24.0}, {"release_ms", 40.0, 1.0, 500.0}, {"lookahead_ms", 6.0, 0.0, 20.0}],
      "convolution_reverb" => [{"mix", 0.35, 0.0, 1.0}, {"duration_seconds", 0.6, 0.05, 3.0}, {"decay", 3.5, 0.1, 12.0}],
      "hrtf_panner"        => [{"azimuth", 0.0, -::Math::PI, ::Math::PI}, {"elevation", 0.0, -::Math::PI / 2, ::Math::PI / 2}, {"distance_gain", 1.0, 0.0, 1.0}],
    }

    # These settings rebuild processing state or change ramp behaviour.
    def self.live_control?(kind, key)
      return false unless CONTROLS[kind]?.try &.any? { |row| row[0] == key }
      return false if key.in?("delay_seconds", "duration_seconds", "decay", "lookahead_ms", "smoothing_seconds", "bit_depth")
      !(kind == "waveshaper" && key == "drive")
    end

    def self.check_control(key, value)
      unless live_control?(key.type, key.param) && value.to_f32.finite? && valid_value?(key.param, value)
        raise ArgumentError.new("Invalid snapshot control #{key.type}.#{key.param} on #{key.bus}")
      end
    end

    # Editor slider ranges are intentionally narrower than valid runtime values.
    private def self.valid_value?(param, value)
      case param
      when "mix", "room_size", "damping", "distance_gain" then (0..1).includes?(value)
      when "feedback"                                     then (0_f32..0.99_f32).includes?(value.to_f32)
      when "pan"                                          then (-1..1).includes?(value)
      when "ratio"                                        then value >= 1
      when "gain", "knee_db"                              then value >= 0
      when "drive", "attack_ms", "release_ms"             then value.to_f32 > 0
      else
        if param.ends_with?("_hz") || param.ends_with?("_q") || param == "q"
          value > 0
        else
          true
        end
      end
    end

    def each_control(&)
      CONTROLS[type]?.try &.each do |key, default, low, high|
        next unless EffectConfig.live_control?(type, key)
        yield key, num(key, default), low, high
      end
    end

    private def bind_controls(effect)
      case type
      when "reverb"
        reverb_fx = effect.as(ReverbEffect)
        reverb_fx.bind_control(type, "mix", reverb_fx.mix.to_f64) { |v| reverb_fx.mix = v.to_f32 }
        reverb_fx.bind_control(type, "room_size", reverb_fx.room_size.to_f64) { |v| reverb_fx.room_size = v.to_f32 }
        reverb_fx.bind_control(type, "damping", reverb_fx.damping.to_f64) { |v| reverb_fx.damping = v.to_f32 }
      when "delay"
        delay_fx = effect.as(DelayEffect)
        delay_fx.bind_control(type, "mix", delay_fx.mix.to_f64) { |v| delay_fx.mix = v.to_f32 }
        delay_fx.bind_control(type, "feedback", delay_fx.feedback.to_f64) { |v| delay_fx.feedback = v.to_f32 }
        delay_fx.bind_control(type, "damping", delay_fx.damping.to_f64) { |v| delay_fx.damping = v.to_f32 }
      when "eq"
        eq_fx = effect.as(EQFilter)
        eq_fx.bind_control(type, "low_gain_db", eq_fx.low_gain_db.to_f64) { |v| eq_fx.configure(low_gain_db: v) }
        eq_fx.bind_control(type, "mid_gain_db", eq_fx.mid_gain_db.to_f64) { |v| eq_fx.configure(mid_gain_db: v) }
        eq_fx.bind_control(type, "high_gain_db", eq_fx.high_gain_db.to_f64) { |v| eq_fx.configure(high_gain_db: v) }
        eq_fx.bind_control(type, "low_freq_hz", eq_fx.low_freq_hz.to_f64) { |v| eq_fx.configure(low_freq_hz: v) }
        eq_fx.bind_control(type, "mid_freq_hz", eq_fx.mid_freq_hz.to_f64) { |v| eq_fx.configure(mid_freq_hz: v) }
        eq_fx.bind_control(type, "high_freq_hz", eq_fx.high_freq_hz.to_f64) { |v| eq_fx.configure(high_freq_hz: v) }
        eq_fx.bind_control(type, "low_q", eq_fx.low_q.to_f64) { |v| eq_fx.configure(low_q: v) }
        eq_fx.bind_control(type, "mid_q", eq_fx.mid_q.to_f64) { |v| eq_fx.configure(mid_q: v) }
        eq_fx.bind_control(type, "high_q", eq_fx.high_q.to_f64) { |v| eq_fx.configure(high_q: v) }
      when "biquad"
        biquad_fx = effect.as(BiquadFilter)
        biquad_fx.bind_control(type, "cutoff_hz", biquad_fx.cutoff_hz.to_f64) { |v| biquad_fx.configure(cutoff_hz: v) }
        biquad_fx.bind_control(type, "q", biquad_fx.q.to_f64) { |v| biquad_fx.configure(q: v) }
        biquad_fx.bind_control(type, "gain_db", biquad_fx.gain_db.to_f64) { |v| biquad_fx.configure(gain_db: v) }
      when "compressor"
        compressor_fx = effect.as(Compressor)
        compressor_fx.bind_control(type, "threshold_db", compressor_fx.threshold_db.to_f64) { |v| compressor_fx.threshold_db = v }
        compressor_fx.bind_control(type, "ratio", compressor_fx.ratio.to_f64) { |v| compressor_fx.ratio = v }
        compressor_fx.bind_control(type, "attack_ms", compressor_fx.attack_ms.to_f64) { |v| compressor_fx.attack_ms = v }
        compressor_fx.bind_control(type, "release_ms", compressor_fx.release_ms.to_f64) { |v| compressor_fx.release_ms = v }
        compressor_fx.bind_control(type, "makeup_db", compressor_fx.makeup_db.to_f64) { |v| compressor_fx.makeup_db = v }
      when "limiter"
        limiter_fx = effect.as(Compressor)
        limiter_fx.bind_control(type, "ceiling_db", limiter_fx.threshold_db.to_f64) { |v| limiter_fx.threshold_db = v }
        limiter_fx.bind_control(type, "release_ms", limiter_fx.release_ms.to_f64) { |v| limiter_fx.release_ms = v }
      when "distortion"
        distortion_fx = effect.as(DistortionEffect)
        distortion_fx.bind_control(type, "drive", distortion_fx.drive.to_f64) { |v| distortion_fx.drive = v.to_f32 }
        distortion_fx.bind_control(type, "mix", distortion_fx.mix.to_f64) { |v| distortion_fx.mix = v.to_f32 }
      when "panning"
        panning_fx = effect.as(PanningControl)
        panning_fx.bind_control(type, "pan", panning_fx.pan.to_f64) { |v| panning_fx.set_pan(v, 0.0) }
      when "volume"
        volume_fx = effect.as(VolumeControl)
        volume_fx.bind_control(type, "gain", volume_fx.gain.to_f64) { |v| volume_fx.set_gain(v, 0.0) }
      else
        bind_advanced_controls(effect)
      end
    end

    private def bind_advanced_controls(effect)
      case type
      when "waveshaper"
        waveshaper_fx = effect.as(WaveShaperEffect)
        waveshaper_fx.bind_control(type, "mix", waveshaper_fx.mix.to_f64) { |v| waveshaper_fx.mix = v.to_f32 }
      when "lookahead_compressor"
        lookahead_compressor_fx = effect.as(LookaheadCompressor)
        lookahead_compressor_fx.bind_control(type, "threshold_db", lookahead_compressor_fx.threshold_db.to_f64) { |v| lookahead_compressor_fx.threshold_db = v.to_f32 }
        lookahead_compressor_fx.bind_control(type, "ratio", lookahead_compressor_fx.ratio.to_f64) { |v| lookahead_compressor_fx.ratio = v.to_f32 }
        lookahead_compressor_fx.bind_control(type, "attack_ms", lookahead_compressor_fx.attack_ms.to_f64) { |v| lookahead_compressor_fx.attack_ms = v.to_f32 }
        lookahead_compressor_fx.bind_control(type, "release_ms", lookahead_compressor_fx.release_ms.to_f64) { |v| lookahead_compressor_fx.release_ms = v.to_f32 }
        lookahead_compressor_fx.bind_control(type, "knee_db", lookahead_compressor_fx.knee_db.to_f64) { |v| lookahead_compressor_fx.knee_db = v.to_f32 }
        lookahead_compressor_fx.bind_control(type, "makeup_db", lookahead_compressor_fx.makeup_db.to_f64) { |v| lookahead_compressor_fx.makeup_db = v.to_f32 }
      when "lookahead_limiter"
        lookahead_limiter_fx = effect.as(LookaheadCompressor)
        lookahead_limiter_fx.bind_control(type, "ceiling_db", lookahead_limiter_fx.threshold_db.to_f64) { |v| lookahead_limiter_fx.threshold_db = v.to_f32 }
        lookahead_limiter_fx.bind_control(type, "knee_db", lookahead_limiter_fx.knee_db.to_f64) { |v| lookahead_limiter_fx.knee_db = v.to_f32 }
        lookahead_limiter_fx.bind_control(type, "release_ms", lookahead_limiter_fx.release_ms.to_f64) { |v| lookahead_limiter_fx.release_ms = v.to_f32 }
      when "convolution_reverb"
        convolution_reverb_fx = effect.as(ConvolutionReverb)
        convolution_reverb_fx.bind_control(type, "mix", convolution_reverb_fx.mix.to_f64) { |v| convolution_reverb_fx.mix = v.to_f32 }
      when "hrtf_panner"
        hrtf_panner_fx = effect.as(HrtfPanner)
        hrtf_panner_fx.bind_control(type, "azimuth", hrtf_panner_fx.azimuth.to_f64) { |v| hrtf_panner_fx.azimuth = v.to_f32 }
        hrtf_panner_fx.bind_control(type, "elevation", hrtf_panner_fx.elevation.to_f64) { |v| hrtf_panner_fx.elevation = v.to_f32 }
        hrtf_panner_fx.bind_control(type, "distance_gain", hrtf_panner_fx.distance_gain.to_f64) { |v| hrtf_panner_fx.distance_gain = v.to_f32 }
      end
    end

    def instantiate : Effect
      effect = build_effect
      bind_controls(effect)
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
    sends : Array(SendConfig) = [] of SendConfig, duck : DuckConfig? = nil, clip_priority : Int32 = 0 do
    def to_json_any : JSON::Any
      data = {
        "name"    => JSON::Any.new(name),
        "parent"  => JSON::Any.new(parent),
        "gain"    => JSON::Any.new(gain.to_f64),
        "effects" => JSON::Any.new(effects.map(&.to_json_any)),
      }
      data["clip_priority"] = JSON::Any.new(clip_priority.to_i64) unless clip_priority.zero?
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
      priority = MixerConfig.clip_setting(obj, "clip_priority") || 0
      new(name, parent, gain, effects, sends, obj["duck"]?.try { |config| DuckConfig.from_json_any(config) }, priority)
    end
  end

  alias MixTarget = String | SendTarget | InsertTarget

  # Sparse mixer state. Old gain-only snapshots still load unchanged.
  record MixerSnapshot, name : String, bus_gains : Hash(String, Float32),
    sends : Hash(SendTarget, Float32) = {} of SendTarget => Float32,
    inserts : Hash(InsertTarget, Float64) = {} of InsertTarget => Float64,
    curves : Hash(MixTarget, MixCurve) = {} of MixTarget => MixCurve do
    def tween_for(key : MixTarget, tween : Tween) : Tween
      curve = curves[key]? || return tween
      Tween.new(tween.start_time, tween.duration, tween.easing.with_curve(curve))
    end

    def detached
      copy_with(bus_gains: bus_gains.dup, sends: sends.dup, inserts: inserts.dup, curves: curves.dup)
    end

    def to_json_any : JSON::Any
      gains = {} of String => JSON::Any
      bus_gains.each { |bus_name, val| gains[bus_name] = JSON::Any.new(val.to_f64) }
      data = JSON::Any.new({
        "name"      => JSON::Any.new(name),
        "bus_gains" => JSON::Any.new(gains),
      })
      gain_curves = {} of String => JSON::Any
      curves.each { |key, curve| gain_curves[key] = curve.to_json_any if key.is_a?(String) }
      data.as_h["gain_curves"] = JSON::Any.new(gain_curves) unless gain_curves.empty?
      unless sends.empty?
        data.as_h["sends"] = JSON::Any.new(sends.map do |key, gain|
          entry = JSON.parse({bus: key.bus, target: key.target, gain: gain}.to_json)
          curves[key]?.try { |curve| entry.as_h["curve"] = curve.to_json_any }
          entry
        end)
      end
      unless inserts.empty?
        data.as_h["inserts"] = JSON::Any.new(inserts.map do |key, value|
          entry = JSON.parse({bus: key.bus, index: key.index, type: key.type, param: key.param, value: value}.to_json)
          curves[key]?.try { |curve| entry.as_h["curve"] = curve.to_json_any }
          entry
        end)
      end
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("MixerSnapshot must be an object")
      name = obj["name"]?.try(&.as_s?) || raise ArgumentError.new("MixerSnapshot requires name")
      snapshot = new(name, parse_gains(obj))
      obj["gain_curves"]?.try &.as_h.each do |key, curve|
        raise ArgumentError.new("Mix curve requires a captured gain for #{key}") unless snapshot.bus_gains.has_key?(key)
        snapshot.curves[key] = MixCurve.from_json_any(curve)
      end
      obj["sends"]?.try &.as_a.each do |route|
        key = SendTarget.new(route["bus"].as_s, route["target"].as_s)
        raise ArgumentError.new("Duplicate snapshot send") if snapshot.sends.has_key?(key)
        gain = route["gain"].as_f? || route["gain"].as_i64.to_f64
        raise ArgumentError.new("Invalid snapshot send level") unless (0..1).includes?(gain)
        route["curve"]?.try { |curve| snapshot.curves[key] = MixCurve.from_json_any(curve) }
        snapshot.sends[key] = gain.to_f32
      end
      obj["inserts"]?.try &.as_a.each do |control|
        key = InsertTarget.new(control["bus"].as_s, control["index"].as_i, control["type"].as_s, control["param"].as_s)
        raise ArgumentError.new("Duplicate snapshot insert control") if snapshot.inserts.has_key?(key)
        control["curve"]?.try { |curve| snapshot.curves[key] = MixCurve.from_json_any(curve) }
        snapshot.inserts[key] = control["value"].as_f? || control["value"].as_i64.to_f64
      end
      snapshot
    end

    private def self.parse_gains(obj)
      raw = obj["bus_gains"]?.try(&.as_h?) || {} of String => JSON::Any
      gains = {} of String => Float32
      raw.each do |bus_name, val|
        gain = (val.as_f? || val.as_i64?.try(&.to_f64) || raise ArgumentError.new("Snapshot gain must be numeric")).to_f32
        raise ArgumentError.new("Snapshot gain for #{bus_name} must be in 0..1") unless (0_f32..1_f32).includes?(gain)
        gains[bus_name] = gain
      end
      gains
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
    getter acoustics : AcousticMap?
    getter max_real_clips : Int32?

    # :nodoc:
    def self.clip_setting(obj, key) : Int32?
      raw = obj[key]? || return
      number = raw.as_i64?
      raise ArgumentError.new("Expected a 32-bit integer for #{key}") unless number && (Int32::MIN..Int32::MAX).includes?(number)
      number.to_i
    end

    def initialize(@master_gain : Float32 = 1.0_f32,
                   @master_effects : Array(EffectConfig) = [] of EffectConfig,
                   @buses : Array(BusConfig) = [] of BusConfig,
                   @snapshots : Hash(String, MixerSnapshot) = {} of String => MixerSnapshot,
                   @parameters : Hash(String, MixParameter) = {} of String => MixParameter,
                   @acoustics : AcousticMap? = nil, @max_real_clips : Int32? = nil)
      if (limit = @max_real_clips) && limit < 1
        raise ArgumentError.new("Real clip limit must be positive")
      end
      @acoustics.try(&.validate(@snapshots, @buses))
      check_parameters
      @snapshots.each_value { |snapshot| validate_controls(snapshot) }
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
      @max_real_clips.try { |value| mixer.max_real_clips = value }
      mixer.gain(mixer.master, @master_gain)
      mixer.clear_effects(mixer.master)
      @master_effects.each { |cfg| mixer.add_effect(mixer.master, cfg.instantiate) }

      @buses.each do |cfg|
        parent = map[cfg.parent]? || raise ArgumentError.new("Bus #{cfg.name} references unknown parent #{cfg.parent}")
        bus = mixer.bus(parent, cfg.gain, clip_priority: cfg.clip_priority)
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
      @max_real_clips.try { |limit| result.as_h["max_real_clips"] = JSON::Any.new(limit.to_i64) }
      @acoustics.try { |map| result.as_h["acoustics"] = map.to_json_any }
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
      limit = clip_setting(obj, "max_real_clips")
      new(master_gain, master_fx, buses, snapshots, parameters, obj["acoustics"]?.try { |node| AcousticMap.from_json_any(node) }, limit)
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end
