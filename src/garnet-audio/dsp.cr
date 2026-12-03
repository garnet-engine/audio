module Garnet::Audio
  # Stereo peak and RMS levels measured on one mixer bus during the last render block.
  record BusMeter, peak_left : Float32 = 0_f32, peak_right : Float32 = 0_f32,
    rms_left : Float32 = 0_f32, rms_right : Float32 = 0_f32

  # Real-time stereo DSP effect inserted onto a `Mixer` bus.
  abstract class Effect
    property? bypassed : Bool = false

    # Processes interleaved stereo *buffer* (`frames * 2` Float32 samples) in place.
    abstract def process(buffer : Slice(Float32), sample_rate : Int32) : Nil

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

  # Stereo feed-forward dynamics compressor / brickwall limiter.
  class Compressor < Effect
    property threshold_db : Float64
    property ratio : Float64
    property attack_ms : Float64
    property release_ms : Float64
    property makeup_db : Float64
    getter last_gain_reduction_db : Float64 = 0.0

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
      @envelope = 0.0
      @last_gain_reduction_db = 0.0
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      attack_coeff = ::Math.exp(-1.0 / (sample_rate * (@attack_ms * 0.001)))
      release_coeff = ::Math.exp(-1.0 / (sample_rate * (@release_ms * 0.001)))
      makeup = 10.0 ** (@makeup_db / 20.0)
      frames = buffer.size // 2
      peak_reduction = 0.0

      frames.times do |frame|
        idx = frame * 2
        level = {buffer[idx].abs, buffer[idx + 1].abs}.max.to_f64
        coeff = level > @envelope ? attack_coeff : release_coeff
        @envelope = coeff * @envelope + (1.0 - coeff) * level

        env_db = @envelope > 1e-6 ? 20.0 * ::Math.log10(@envelope) : -120.0
        gain_reduction = env_db > @threshold_db ? (env_db - @threshold_db) * (1.0 - 1.0 / @ratio) : 0.0
        peak_reduction = gain_reduction if gain_reduction > peak_reduction
        gain = (10.0 ** (-gain_reduction / 20.0) * makeup).to_f32
        buffer[idx] *= gain
        buffer[idx + 1] *= gain
      end
      @last_gain_reduction_db = peak_reduction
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
end
