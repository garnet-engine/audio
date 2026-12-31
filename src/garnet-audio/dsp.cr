module Garnet::Audio
  # Stereo peak and RMS levels measured on one mixer bus during the last render block.
  record BusMeter, peak_left : Float32 = 0_f32, peak_right : Float32 = 0_f32,
    rms_left : Float32 = 0_f32, rms_right : Float32 = 0_f32

  # Real-time stereo DSP effect inserted onto a `Mixer` bus.
  abstract class Effect
    property? bypassed : Bool = false

    # Processes interleaved stereo *buffer* (`frames * 2` Float32 samples) in place.
    abstract def process(buffer : Slice(Float32), sample_rate : Int32) : Nil

    # Automation and scheduled events can split one render into many calls.
    protected def process_segment(buffer, rate, offset)
      process(buffer, rate)
    end

    # Clears internal delay/filter state.
    def reset : Nil
    end
  end

  # RBJ Audio EQ Cookbook stereo biquad filter supporting low-pass, high-pass,
  # band-pass, notch, peaking EQ, and low/high shelves.
  class BiquadFilter < Effect
    enum Mode
      LowPass
      HighPass
      BandPass
      Notch
      Peaking
      LowShelf
      HighShelf
    end

    getter mode : Mode
    getter cutoff_hz : Float64
    getter q : Float64
    getter gain_db : Float64

    @b0 = 1.0
    @b1 = 0.0
    @b2 = 0.0
    @a1 = 0.0
    @a2 = 0.0
    @last_rate = 0
    @z1_l = 0.0
    @z2_l = 0.0
    @z1_r = 0.0
    @z2_r = 0.0

    def initialize(@mode : Mode = Mode::LowPass, @cutoff_hz : Float64 = 1000.0,
                   @q : Float64 = 0.70710678, @gain_db : Float64 = 0.0)
      validate_params
    end

    def configure(*, mode : Mode = @mode, cutoff_hz : Float64 = @cutoff_hz,
                  q : Float64 = @q, gain_db : Float64 = @gain_db) : Nil
      @mode, @cutoff_hz, @q, @gain_db = mode, cutoff_hz, q, gain_db
      validate_params
      @last_rate = 0
    end

    def reset : Nil
      @z1_l = @z2_l = @z1_r = @z2_r = 0.0
    end

    # Steady-state magnitude in dB, with a finite floor at transmission zeros.
    # Reuse the render coefficients without changing either channel's history.
    def response_db(frequency_hz : Number, sample_rate : Int32 = SAMPLE_RATE) : Float64
      Audio.check_rate(sample_rate)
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

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      update_coefficients(sample_rate) if sample_rate != @last_rate
      frames = buffer.size // 2
      frames.times do |frame|
        idx = frame * 2
        xl = buffer[idx].to_f64
        yl = @b0 * xl + @z1_l
        @z1_l = @b1 * xl - @a1 * yl + @z2_l
        @z2_l = @b2 * xl - @a2 * yl
        buffer[idx] = yl.to_f32

        xr = buffer[idx + 1].to_f64
        yr = @b0 * xr + @z1_r
        @z1_r = @b1 * xr - @a1 * yr + @z2_r
        @z2_r = @b2 * xr - @a2 * yr
        buffer[idx + 1] = yr.to_f32
      end
    end

    private def validate_params : Nil
      raise ArgumentError.new("Biquad cutoff_hz must be > 0") unless @cutoff_hz.finite? && @cutoff_hz > 0.0
      raise ArgumentError.new("Biquad q must be > 0") unless @q.finite? && @q > 0.0
      raise ArgumentError.new("Biquad gain_db must be finite") unless @gain_db.finite?
    end

    private def update_coefficients(sample_rate : Int32) : Nil
      @last_rate = sample_rate
      freq = @cutoff_hz.clamp(10.0, sample_rate * 0.49)
      w0 = 2.0 * ::Math::PI * freq / sample_rate
      cos_w0 = ::Math.cos(w0)
      sin_w0 = ::Math.sin(w0)
      alpha = sin_w0 / (2.0 * @q)
      amp = 10.0 ** (@gain_db / 40.0)

      b0, b1, b2, a0, a1, a2 = compute_rbj(cos_w0, sin_w0, alpha, amp)
      @b0 = b0 / a0
      @b1 = b1 / a0
      @b2 = b2 / a0
      @a1 = a1 / a0
      @a2 = a2 / a0
    end

    private def compute_rbj(cos_w0 : Float64, sin_w0 : Float64, alpha : Float64, amp : Float64)
      case @mode
      in .low_pass?
        {(1.0 - cos_w0) * 0.5, 1.0 - cos_w0, (1.0 - cos_w0) * 0.5, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha}
      in .high_pass?
        {(1.0 + cos_w0) * 0.5, -(1.0 + cos_w0), (1.0 + cos_w0) * 0.5, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha}
      in .band_pass?
        {alpha, 0.0, -alpha, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha}
      in .notch?
        {1.0, -2.0 * cos_w0, 1.0, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha}
      in .peaking?
        {1.0 + alpha * amp, -2.0 * cos_w0, 1.0 - alpha * amp, 1.0 + alpha / amp, -2.0 * cos_w0, 1.0 - alpha / amp}
      in .low_shelf?
        beta = 2.0 * ::Math.sqrt(amp) * alpha
        {amp * ((amp + 1.0) - (amp - 1.0) * cos_w0 + beta),
         2.0 * amp * ((amp - 1.0) - (amp + 1.0) * cos_w0),
         amp * ((amp + 1.0) - (amp - 1.0) * cos_w0 - beta),
         (amp + 1.0) + (amp - 1.0) * cos_w0 + beta,
         -2.0 * ((amp - 1.0) + (amp + 1.0) * cos_w0),
         (amp + 1.0) + (amp - 1.0) * cos_w0 - beta}
      in .high_shelf?
        beta = 2.0 * ::Math.sqrt(amp) * alpha
        {amp * ((amp + 1.0) + (amp - 1.0) * cos_w0 + beta),
         -2.0 * amp * ((amp - 1.0) + (amp + 1.0) * cos_w0),
         amp * ((amp + 1.0) + (amp - 1.0) * cos_w0 - beta),
         (amp + 1.0) - (amp - 1.0) * cos_w0 + beta,
         2.0 * ((amp - 1.0) - (amp + 1.0) * cos_w0),
         (amp + 1.0) - (amp - 1.0) * cos_w0 - beta}
      end
    end
  end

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

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      process_segment(buffer, sample_rate, 0)
    end

    protected def process_segment(buffer, rate, offset)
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

  # Stereo feedback delay with one-pole high-frequency damping.
  class DelayEffect < Effect
    property delay_seconds : Float64
    property feedback : Float32
    property mix : Float32
    property damping : Float32

    @line = Slice(Float32).empty
    @write = 0
    @lp_l = 0_f32
    @lp_r = 0_f32
    @rate = 0

    def initialize(@delay_seconds : Float64 = 0.25, @feedback : Float32 = 0.35_f32,
                   @mix : Float32 = 0.3_f32, @damping : Float32 = 0.2_f32)
      raise ArgumentError.new("Delay seconds must be in (0, 5]") unless @delay_seconds > 0.0 && @delay_seconds <= 5.0
      raise ArgumentError.new("Delay feedback must be in [0, 0.99]") unless (0_f32..0.99_f32).includes?(@feedback)
      raise ArgumentError.new("Delay mix must be in [0, 1]") unless (0_f32..1_f32).includes?(@mix)
    end

    def reset : Nil
      @line.fill(0_f32)
      @write = 0
      @lp_l = @lp_r = 0_f32
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      delay_frames = {(sample_rate * @delay_seconds).round.to_i, 1}.max
      if @rate != sample_rate || @line.size != delay_frames * 2
        @rate = sample_rate
        @line = Slice(Float32).new(delay_frames * 2, 0_f32)
        @write = 0
      end
      dry = 1_f32 - @mix
      damp = @damping.clamp(0_f32, 0.95_f32)
      frames = buffer.size // 2
      frames.times do |frame|
        idx = frame * 2
        pos = @write * 2
        dl = @line[pos]
        dr = @line[pos + 1]
        @lp_l = dl * (1_f32 - damp) + @lp_l * damp
        @lp_r = dr * (1_f32 - damp) + @lp_r * damp

        in_l = buffer[idx]
        in_r = buffer[idx + 1]
        @line[pos] = in_l + @lp_l * @feedback
        @line[pos + 1] = in_r + @lp_r * @feedback
        buffer[idx] = in_l * dry + dl * @mix
        buffer[idx + 1] = in_r * dry + dr * @mix

        @write += 1
        @write = 0 if @write >= delay_frames
      end
    end
  end

  # Schroeder / Freeverb-style stereo reverb (4 parallel damped comb filters
  # per channel feeding 2 series allpass diffusers).
  class ReverbEffect < Effect
    COMB_DELAYS_L    = {1116, 1188, 1277, 1356}
    COMB_DELAYS_R    = {1139, 1211, 1300, 1379}
    ALLPASS_DELAYS_L = {556, 441}
    ALLPASS_DELAYS_R = {579, 464}

    private class CombFilter
      @buffer : Slice(Float32)
      @index = 0
      @store = 0_f32

      def initialize(size : Int32)
        @buffer = Slice(Float32).new({size, 1}.max, 0_f32)
      end

      def reset : Nil
        @buffer.fill(0_f32)
        @index = 0
        @store = 0_f32
      end

      def tick(input : Float32, feedback : Float32, damp : Float32) : Float32
        output = @buffer[@index]
        @store = output * (1_f32 - damp) + @store * damp
        @buffer[@index] = input + @store * feedback
        @index += 1
        @index = 0 if @index >= @buffer.size
        output
      end
    end

    private class AllpassFilter
      @buffer : Slice(Float32)
      @index = 0

      def initialize(size : Int32)
        @buffer = Slice(Float32).new({size, 1}.max, 0_f32)
      end

      def reset : Nil
        @buffer.fill(0_f32)
        @index = 0
      end

      def tick(input : Float32) : Float32
        delayed = @buffer[@index]
        output = -input + delayed
        @buffer[@index] = input + delayed * 0.5_f32
        @index += 1
        @index = 0 if @index >= @buffer.size
        output
      end
    end

    property room_size : Float32
    property damping : Float32
    property mix : Float32

    @combs_l = [] of CombFilter
    @combs_r = [] of CombFilter
    @allpass_l = [] of AllpassFilter
    @allpass_r = [] of AllpassFilter
    @rate = 0

    def initialize(@room_size : Float32 = 0.6_f32, @damping : Float32 = 0.4_f32, @mix : Float32 = 0.25_f32)
      raise ArgumentError.new("Reverb room_size must be in [0, 1]") unless (0_f32..1_f32).includes?(@room_size)
      raise ArgumentError.new("Reverb damping must be in [0, 1]") unless (0_f32..1_f32).includes?(@damping)
      raise ArgumentError.new("Reverb mix must be in [0, 1]") unless (0_f32..1_f32).includes?(@mix)
    end

    def reset : Nil
      @combs_l.each(&.reset)
      @combs_r.each(&.reset)
      @allpass_l.each(&.reset)
      @allpass_r.each(&.reset)
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      rebuild(sample_rate) if @rate != sample_rate
      feedback = (0.7_f32 + @room_size * 0.28_f32).clamp(0_f32, 0.98_f32)
      damp = (@damping * 0.6_f32).clamp(0_f32, 0.95_f32)
      dry = 1_f32 - @mix
      frames = buffer.size // 2

      frames.times do |frame|
        idx = frame * 2
        in_l = buffer[idx]
        in_r = buffer[idx + 1]
        mono = (in_l + in_r) * 0.015_f32

        wet_l = 0_f32
        wet_r = 0_f32
        @combs_l.each { |comb| wet_l += comb.tick(mono, feedback, damp) }
        @combs_r.each { |comb| wet_r += comb.tick(mono, feedback, damp) }
        @allpass_l.each { |filter| wet_l = filter.tick(wet_l) }
        @allpass_r.each { |filter| wet_r = filter.tick(wet_r) }

        buffer[idx] = in_l * dry + wet_l * @mix
        buffer[idx + 1] = in_r * dry + wet_r * @mix
      end
    end

    private def rebuild(sample_rate : Int32) : Nil
      @rate = sample_rate
      scale = sample_rate / 44_100.0
      @combs_l = COMB_DELAYS_L.map { |len| CombFilter.new((len * scale).round.to_i) }.to_a
      @combs_r = COMB_DELAYS_R.map { |len| CombFilter.new((len * scale).round.to_i) }.to_a
      @allpass_l = ALLPASS_DELAYS_L.map { |len| AllpassFilter.new((len * scale).round.to_i) }.to_a
      @allpass_r = ALLPASS_DELAYS_R.map { |len| AllpassFilter.new((len * scale).round.to_i) }.to_a
    end
  end

  # Nonlinear waveshaping modes for `DistortionEffect`.
  enum DistortionKind
    HardClip
    SoftClip
    Foldback
    BitCrush
  end

  # Stereo distortion / waveshaper effect supporting hard clipping, soft tanh
  # saturation, wavefolder foldback, and bit-depth quantization (bitcrush).
  class DistortionEffect < Effect
    property kind : DistortionKind
    getter drive : Float32
    getter mix : Float32
    getter bit_depth : Int32

    def initialize(@kind : DistortionKind = DistortionKind::SoftClip,
                   drive : Number = 2.0_f32,
                   mix : Number = 1.0_f32,
                   @bit_depth : Int32 = 8)
      @drive = drive.to_f32
      @mix = mix.to_f32
      validate_params
    end

    def drive=(value : Number) : Float32
      val = value.to_f32
      raise ArgumentError.new("Distortion drive must be finite and > 0") unless val.finite? && val > 0_f32
      @drive = val
    end

    def mix=(value : Number) : Float32
      val = value.to_f32
      raise ArgumentError.new("Distortion mix must be in [0, 1]") unless (0_f32..1_f32).includes?(val)
      @mix = val
    end

    def bit_depth=(value : Int32) : Int32
      raise ArgumentError.new("Distortion bit_depth must be in 1..24") unless (1..24).includes?(value)
      @bit_depth = value
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      dry = 1_f32 - @mix
      buffer.size.times do |idx|
        input = buffer[idx]
        wet = shape(input * @drive)
        buffer[idx] = input * dry + wet * @mix
      end
    end

    private def validate_params : Nil
      raise ArgumentError.new("Distortion drive must be finite and > 0") unless @drive.finite? && @drive > 0_f32
      raise ArgumentError.new("Distortion mix must be in [0, 1]") unless (0_f32..1_f32).includes?(@mix)
      raise ArgumentError.new("Distortion bit_depth must be in 1..24") unless (1..24).includes?(@bit_depth)
    end

    private def shape(driven : Float32) : Float32
      case @kind
      in .hard_clip?
        driven.clamp(-1_f32, 1_f32)
      in .soft_clip?
        ::Math.tanh(driven.to_f64).to_f32
      in .foldback?
        fold_sample(driven.to_f64).to_f32
      in .bit_crush?
        crush_sample(driven.clamp(-1_f32, 1_f32))
      end
    end

    private def fold_sample(val : Float64) : Float64
      phase = 0.25 * (val - 1.0)
      wrapped = phase - phase.floor
      4.0 * (wrapped - 0.5).abs - 1.0
    end

    private def crush_sample(clamped : Float32) : Float32
      steps = (1_i64 << (@bit_depth - 1)).to_f64
      ((clamped.to_f64 * steps).round / steps).clamp(-1.0, 1.0).to_f32
    end
  end

  # Three-band stereo parametric EQ (low-shelf, mid-peaking, high-shelf).
  class EQFilter < Effect
    getter low_gain_db : Float64
    getter low_freq_hz : Float64
    getter low_q : Float64
    getter mid_gain_db : Float64
    getter mid_freq_hz : Float64
    getter mid_q : Float64
    getter high_gain_db : Float64
    getter high_freq_hz : Float64
    getter high_q : Float64

    @low : BiquadFilter
    @mid : BiquadFilter
    @high : BiquadFilter

    def initialize(@low_gain_db : Float64 = 0.0, @mid_gain_db : Float64 = 0.0, @high_gain_db : Float64 = 0.0,
                   *, @low_freq_hz : Float64 = 120.0, @mid_freq_hz : Float64 = 1000.0, @high_freq_hz : Float64 = 6000.0,
                   @low_q : Float64 = 0.70710678, @mid_q : Float64 = 1.0, @high_q : Float64 = 0.70710678)
      @low = BiquadFilter.new(BiquadFilter::Mode::LowShelf, @low_freq_hz, @low_q, @low_gain_db)
      @mid = BiquadFilter.new(BiquadFilter::Mode::Peaking, @mid_freq_hz, @mid_q, @mid_gain_db)
      @high = BiquadFilter.new(BiquadFilter::Mode::HighShelf, @high_freq_hz, @high_q, @high_gain_db)
    end

    def configure(*, low_gain_db : Float64 = @low_gain_db, low_freq_hz : Float64 = @low_freq_hz, low_q : Float64 = @low_q,
                  mid_gain_db : Float64 = @mid_gain_db, mid_freq_hz : Float64 = @mid_freq_hz, mid_q : Float64 = @mid_q,
                  high_gain_db : Float64 = @high_gain_db, high_freq_hz : Float64 = @high_freq_hz, high_q : Float64 = @high_q) : Nil
      @low_gain_db, @low_freq_hz, @low_q = low_gain_db, low_freq_hz, low_q
      @mid_gain_db, @mid_freq_hz, @mid_q = mid_gain_db, mid_freq_hz, mid_q
      @high_gain_db, @high_freq_hz, @high_q = high_gain_db, high_freq_hz, high_q
      @low.configure(mode: BiquadFilter::Mode::LowShelf, cutoff_hz: @low_freq_hz, q: @low_q, gain_db: @low_gain_db)
      @mid.configure(mode: BiquadFilter::Mode::Peaking, cutoff_hz: @mid_freq_hz, q: @mid_q, gain_db: @mid_gain_db)
      @high.configure(mode: BiquadFilter::Mode::HighShelf, cutoff_hz: @high_freq_hz, q: @high_q, gain_db: @high_gain_db)
    end

    def reset : Nil
      @low.reset
      @mid.reset
      @high.reset
    end

    # Cascaded stage magnitudes add in decibels.
    def response_db(frequency_hz : Number, sample_rate : Int32 = SAMPLE_RATE) : Float64
      low = @low.response_db(frequency_hz, sample_rate)
      return 0.0 if @bypassed
      low + @mid.response_db(frequency_hz, sample_rate) + @high.response_db(frequency_hz, sample_rate)
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      @low.process(buffer, sample_rate)
      @mid.process(buffer, sample_rate)
      @high.process(buffer, sample_rate)
    end
  end

  # Stereo equal-power panning insert effect (`-1.0..1.0`) with smooth ramping.
  class PanningControl < Effect
    getter pan : Float32
    getter current_pan : Float32
    property smoothing_seconds : Float64

    @ramp_start : Float32
    @ramp_duration_seconds : Float64 = 0.0
    @ramp_elapsed_seconds : Float64 = 0.0

    def initialize(pan : Number = 0.0_f32, *, @smoothing_seconds : Float64 = 0.005)
      val = validate_pan(pan.to_f32)
      validate_duration(@smoothing_seconds)
      @pan = val
      @current_pan = val
      @ramp_start = val
    end

    def pan=(value : Number) : Float32
      set_pan(value, @smoothing_seconds)
      @pan
    end

    def set_pan(target : Number, duration_seconds : Float64 = @smoothing_seconds) : Nil
      val = validate_pan(target.to_f32)
      validate_duration(duration_seconds)
      @pan = val
      if duration_seconds == 0.0
        @current_pan = val
        @ramp_start = val
        @ramp_duration_seconds = 0.0
        @ramp_elapsed_seconds = 0.0
      else
        @ramp_start = @current_pan
        @ramp_duration_seconds = duration_seconds
        @ramp_elapsed_seconds = 0.0
      end
    end

    def reset : Nil
      @current_pan = @pan
      @ramp_start = @pan
      @ramp_duration_seconds = 0.0
      @ramp_elapsed_seconds = 0.0
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      dt = 1.0 / sample_rate.to_f64
      frames.times do |frame|
        pan_now = advance_pan(dt)
        angle = (pan_now.to_f64 + 1.0) * 0.25 * ::Math::PI
        left_gain = ::Math.cos(angle).to_f32
        right_gain = ::Math.sin(angle).to_f32
        idx = frame * 2
        buffer[idx] *= left_gain
        buffer[idx + 1] *= right_gain
      end
    end

    private def advance_pan(dt : Float64) : Float32
      return @current_pan if @ramp_duration_seconds <= 0.0
      @ramp_elapsed_seconds += dt
      if @ramp_elapsed_seconds >= @ramp_duration_seconds
        @current_pan = @pan
        @ramp_duration_seconds = 0.0
      else
        progress = @ramp_elapsed_seconds / @ramp_duration_seconds
        @current_pan = (@ramp_start + (@pan - @ramp_start) * progress).to_f32
      end
      @current_pan
    end

    private def validate_pan(val : Float32) : Float32
      raise ArgumentError.new("PanningControl pan must be in [-1, 1]") unless (-1_f32..1_f32).includes?(val)
      val
    end

    private def validate_duration(secs : Float64) : Nil
      raise ArgumentError.new("PanningControl duration must be finite and >= 0") unless secs.finite? && secs >= 0.0
    end
  end

  # Stereo dB / linear gain insert effect with smooth per-sample ramping.
  class VolumeControl < Effect
    getter gain : Float32
    getter current_gain : Float32
    property smoothing_seconds : Float64

    @ramp_start : Float32
    @ramp_duration_seconds : Float64 = 0.0
    @ramp_elapsed_seconds : Float64 = 0.0

    def initialize(gain : Number = 1.0_f32, *, @smoothing_seconds : Float64 = 0.005)
      val = validate_gain(gain.to_f32)
      validate_duration(@smoothing_seconds)
      @gain = val
      @current_gain = val
      @ramp_start = val
    end

    def self.from_db(db : Number, *, smoothing_seconds : Float64 = 0.005) : self
      new(db_to_linear(db.to_f64), smoothing_seconds: smoothing_seconds)
    end

    def self.db_to_linear(db : Float64) : Float32
      raise ArgumentError.new("VolumeControl dB must be finite") unless db.finite?
      return 0_f32 if db <= -120.0
      (10.0 ** (db / 20.0)).to_f32
    end

    def self.linear_to_db(gain : Float32) : Float64
      return -120.0 if gain <= 1e-6_f32
      20.0 * ::Math.log10(gain.to_f64)
    end

    def gain_db : Float64
      VolumeControl.linear_to_db(@gain)
    end

    def gain=(value : Number) : Float32
      set_gain(value, @smoothing_seconds)
      @gain
    end

    def gain_db=(db : Number) : Float64
      set_gain_db(db, @smoothing_seconds)
      db.to_f64
    end

    def set_gain(target : Number, duration_seconds : Float64 = @smoothing_seconds) : Nil
      val = validate_gain(target.to_f32)
      validate_duration(duration_seconds)
      @gain = val
      if duration_seconds == 0.0
        @current_gain = val
        @ramp_start = val
        @ramp_duration_seconds = 0.0
        @ramp_elapsed_seconds = 0.0
      else
        @ramp_start = @current_gain
        @ramp_duration_seconds = duration_seconds
        @ramp_elapsed_seconds = 0.0
      end
    end

    def set_gain_db(db : Number, duration_seconds : Float64 = @smoothing_seconds) : Nil
      set_gain(VolumeControl.db_to_linear(db.to_f64), duration_seconds)
    end

    def reset : Nil
      @current_gain = @gain
      @ramp_start = @gain
      @ramp_duration_seconds = 0.0
      @ramp_elapsed_seconds = 0.0
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      dt = 1.0 / sample_rate.to_f64
      frames.times do |frame|
        gain_now = advance_gain(dt)
        idx = frame * 2
        buffer[idx] *= gain_now
        buffer[idx + 1] *= gain_now
      end
    end

    private def advance_gain(dt : Float64) : Float32
      return @current_gain if @ramp_duration_seconds <= 0.0
      @ramp_elapsed_seconds += dt
      if @ramp_elapsed_seconds >= @ramp_duration_seconds
        @current_gain = @gain
        @ramp_duration_seconds = 0.0
      else
        progress = @ramp_elapsed_seconds / @ramp_duration_seconds
        @current_gain = (@ramp_start + (@gain - @ramp_start) * progress).to_f32
      end
      @current_gain
    end

    private def validate_gain(val : Float32) : Float32
      raise ArgumentError.new("VolumeControl gain must be finite and >= 0") unless val.finite? && val >= 0_f32
      val
    end

    private def validate_duration(secs : Float64) : Nil
      raise ArgumentError.new("VolumeControl duration must be finite and >= 0") unless secs.finite? && secs >= 0.0
    end
  end
end
