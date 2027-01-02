module Garnet::Audio
  alias BusMeter = Kino::DSP::BusMeter
  alias Effect = Kino::DSP::Processor
  alias BiquadFilter = Kino::DSP::BiquadFilter
  alias DelayEffect = Kino::DSP::Delay
  alias ReverbEffect = Kino::DSP::Reverb
  alias DistortionKind = Kino::DSP::DistortionKind
  alias DistortionEffect = Kino::DSP::Distortion
  alias EQFilter = Kino::DSP::EQFilter
  alias PanningControl = Kino::DSP::PanningControl
  alias VolumeControl = Kino::DSP::VolumeControl

  # Independent stereo maxima over the last render. Peaks are linear and
  # reduction is positive attenuation in dB, before makeup gain.
  record DynamicsMeter, input_peak : Float32 = 0_f32, output_peak : Float32 = 0_f32, reduction_db : Float64 = 0.0

  abstract class DynamicsEffect < Effect
    @input_peak = 0_f32
    @output_peak = 0_f32
    @reduction_peak = 0.0

    def dynamics_meter : DynamicsMeter
      DynamicsMeter.new(@input_peak, @output_peak, @reduction_peak)
    end

    # Steady-state transfer for a constant stereo peak, without advancing
    # the envelope or delay line. Transients can exceed this curve.
    def output_db(input_db : Number) : Float64
      level = input_db.to_f64
      raise ArgumentError.new("Input level must be finite") unless level.finite?
      @bypassed ? level : level - reduction_for(level) + makeup_db
    end

    def reset : Nil
      clear_meter
    end

    private def clear_meter
      @input_peak = @output_peak = 0_f32
      @reduction_peak = 0.0
    end

    def process(buffer : Slice(Float32), sample_rate : Int32, channels : Int32 = 2) : Nil
      process_segment(buffer, sample_rate, 0)
    end

    # :nodoc:
    def process_segment(buffer : Slice(Float32), rate : Int32, offset : Int32) : Nil
      clear_meter if offset.zero?
      if @bypassed
        buffer.each { |sample| @input_peak = sample.abs.to_f32 if sample.abs > @input_peak }
        @output_peak = @input_peak
      else
        process_dynamics(buffer, rate)
      end
    end

    @[AlwaysInline]
    protected def measure_dynamics(peak, left, right, reduction)
      @input_peak = peak.to_f32 if peak > @input_peak
      output = {left.abs, right.abs}.max
      @output_peak = output.to_f32 if output > @output_peak
      @reduction_peak = reduction.to_f64 if reduction > @reduction_peak
    end
  end

  # Stereo feed-forward dynamics compressor / high-ratio limiter.
  class Compressor < DynamicsEffect
    property threshold_db : Float64
    property ratio : Float64
    property attack_ms : Float64
    property release_ms : Float64
    property makeup_db : Float64

    def last_gain_reduction_db : Float64
      @reduction_peak
    end

    @envelope = 0.0

    def initialize(@threshold_db : Float64 = -12.0, @ratio : Float64 = 4.0,
                   @attack_ms : Float64 = 5.0, @release_ms : Float64 = 80.0,
                   @makeup_db : Float64 = 0.0)
      raise ArgumentError.new("Compressor ratio must be >= 1") unless @ratio.finite? && @ratio >= 1.0
      raise ArgumentError.new("Compressor attack/release must be > 0") unless @attack_ms > 0.0 && @release_ms > 0.0
    end

    def self.limiter(*, ceiling_db : Float64 = -1.0, release_ms : Float64 = 40.0) : self
      new(threshold_db: ceiling_db, ratio: 20.0, attack_ms: 0.5, release_ms: release_ms, makeup_db: 0.0)
    end

    def reset : Nil
      super
      @envelope = 0.0
    end

    private def reduction_for(level)
      level > @threshold_db ? (level - @threshold_db) * (1.0 - 1.0 / @ratio) : 0.0
    end

    protected def process_dynamics(buffer : Slice(Float32), sample_rate : Int32) : Nil
      attack_coeff = ::Math.exp(-1.0 / (sample_rate * (@attack_ms * 0.001)))
      release_coeff = ::Math.exp(-1.0 / (sample_rate * (@release_ms * 0.001)))
      makeup = 10.0 ** (@makeup_db / 20.0)
      frames = buffer.size // 2

      frames.times do |frame|
        idx = frame * 2
        peak = {buffer[idx].abs, buffer[idx + 1].abs}.max
        level = peak.to_f64
        coeff = level > @envelope ? attack_coeff : release_coeff
        @envelope = coeff * @envelope + (1.0 - coeff) * level

        env_db = @envelope > 1e-6 ? 20.0 * ::Math.log10(@envelope) : -120.0
        gain_reduction = reduction_for(env_db)
        gain = (10.0 ** (-gain_reduction / 20.0) * makeup).to_f32
        buffer[idx] *= gain
        buffer[idx + 1] *= gain
        measure_dynamics(peak, buffer[idx], buffer[idx + 1], gain_reduction)
      end
    end
  end
end

abstract class Kino::DSP::Processor
  # Automation and scheduled events can split one render into many calls.
  # :nodoc:
  def process_segment(buffer : Slice(Float32), rate : Int32, offset : Int32) : Nil
    process(buffer, rate)
  end
end

class Kino::DSP::BiquadFilter
  # Steady-state magnitude in dB, with a finite floor at transmission zeros.
  # Reuse the render coefficients without changing either channel's history.
  def response_db(frequency_hz : Number, sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE) : Float64
    Garnet::Audio.check_rate(sample_rate)
    unless frequency_hz >= 0 && frequency_hz <= sample_rate * 0.5
      raise ArgumentError.new("Frequency must be between DC and Nyquist")
    end
    return 0.0 if @bypassed
    update_coefficients(sample_rate) if sample_rate != @last_rate
    angle = 2.0 * ::Math::PI * frequency_hz / sample_rate
    cosine = ::Math.cos(angle)
    sine = ::Math.sin(angle)
    # Rotate both polynomials by one sample to evaluate their squared magnitudes.
    numerator = ((@b0 + @b2) * cosine + @b1) ** 2 + ((@b0 - @b2) * sine) ** 2
    denominator = ((1 + @a2) * cosine + @a1) ** 2 + ((1 - @a2) * sine) ** 2
    10.0 * ::Math.log10({numerator / denominator, 1e-15}.max)
  end
end

class Kino::DSP::EQFilter
  # Cascaded stage magnitudes add in decibels.
  def response_db(frequency_hz : Number, sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE) : Float64
    low = @low.response_db(frequency_hz, sample_rate)
    return 0.0 if @bypassed
    low + @mid.response_db(frequency_hz, sample_rate) + @high.response_db(frequency_hz, sample_rate)
  end
end
