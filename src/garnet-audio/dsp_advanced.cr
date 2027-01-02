require "./dsp"

module Garnet::Audio
  alias FFT = Kino::DSP::FFT
  alias ConvolutionReverb = Kino::DSP::ConvolutionReverb
  alias HrtfPanner = Kino::DSP::HrtfPanner
  alias SpectrumAnalyzer = Kino::DSP::SpectrumAnalyzer
  alias WaveShaperEffect = Kino::DSP::WaveShaper

  # Soft-knee lookahead stereo compressor / high-ratio limiter (default 6ms
  # lookahead). Uses a fixed ring buffer for zero-allocation `#process`.
  class LookaheadCompressor < DynamicsEffect
    property threshold_db : Float32
    property knee_db : Float32
    property ratio : Float32
    property attack_ms : Float32
    property release_ms : Float32
    property lookahead_ms : Float32
    property makeup_db : Float32
    getter gain_reduction_db : Float32 = 0_f32

    @delay_l = Slice(Float32).empty
    @delay_r = Slice(Float32).empty
    @delay_cursor = 0
    @delay_len = 0
    @last_rate = 0

    def initialize(threshold_db : Number = -12_f32, ratio : Number = 4_f32, *,
                   knee_db : Number = 6_f32, attack_ms : Number = 3_f32,
                   release_ms : Number = 80_f32, lookahead_ms : Number = 6_f32,
                   makeup_db : Number = 0_f32)
      @threshold_db = threshold_db.to_f32
      @ratio = {ratio.to_f32, 1_f32}.max
      @knee_db = {knee_db.to_f32, 0_f32}.max
      @attack_ms = {attack_ms.to_f32, 0.05_f32}.max
      @release_ms = {release_ms.to_f32, 1_f32}.max
      @lookahead_ms = lookahead_ms.to_f32.clamp(0_f32, 50_f32)
      @makeup_db = makeup_db.to_f32
    end

    def self.limiter(*, ceiling_db : Number = -1_f32, knee_db : Number = 0_f32,
                     release_ms : Number = 40_f32, lookahead_ms : Number = 6_f32) : self
      new(ceiling_db, 100_f32, knee_db: knee_db, attack_ms: 0.2_f32,
        release_ms: release_ms, lookahead_ms: lookahead_ms, makeup_db: 0_f32)
    end

    protected def process_dynamics(buffer : Slice(Float32), sample_rate : Int32) : Nil
      ensure_delay(sample_rate)
      dt = 1.0 / {sample_rate.to_f64, 1.0}.max
      attack_alpha = (1.0 - ::Math.exp(-dt / (@attack_ms.to_f64 * 0.001))).to_f32
      release_alpha = (1.0 - ::Math.exp(-dt / (@release_ms.to_f64 * 0.001))).to_f32
      makeup = (10.0 ** (@makeup_db.to_f64 / 20.0)).to_f32
      frames = buffer.size // 2

      frames.times do |frame|
        idx = frame * 2
        in_l = buffer[idx]
        in_r = buffer[idx + 1]
        peak = {in_l.abs.to_f32, in_r.abs.to_f32}.max
        target_db = compute_reduction_db(peak)
        alpha = target_db < @gain_reduction_db ? attack_alpha : release_alpha
        @gain_reduction_db += (target_db - @gain_reduction_db) * alpha
        gain = (10.0 ** (@gain_reduction_db.to_f64 / 20.0)).to_f32 * makeup

        if @delay_len > 0
          out_l = @delay_l[@delay_cursor]
          out_r = @delay_r[@delay_cursor]
          @delay_l[@delay_cursor] = in_l
          @delay_r[@delay_cursor] = in_r
          @delay_cursor = (@delay_cursor + 1) % @delay_len
          buffer[idx] = out_l * gain
          buffer[idx + 1] = out_r * gain
        else
          buffer[idx] = in_l * gain
          buffer[idx + 1] = in_r * gain
        end
        measure_dynamics(peak, buffer[idx], buffer[idx + 1], -@gain_reduction_db)
      end
    end

    def reset : Nil
      super
      @gain_reduction_db = 0_f32
      @delay_cursor = 0
      @delay_l.fill(0_f32) unless @delay_l.empty?
      @delay_r.fill(0_f32) unless @delay_r.empty?
    end

    private def ensure_delay(sample_rate : Int32) : Nil
      needed = (@lookahead_ms.to_f64 * 0.001 * sample_rate.to_f64).round.to_i
      return if sample_rate == @last_rate && needed == @delay_len
      @last_rate = sample_rate
      @delay_len = needed
      @delay_cursor = 0
      if needed > 0
        @delay_l = Slice(Float32).new(needed, 0_f32)
        @delay_r = Slice(Float32).new(needed, 0_f32)
      else
        @delay_l = Slice(Float32).empty
        @delay_r = Slice(Float32).empty
      end
    end

    private def compute_reduction_db(peak : Float32) : Float32
      return 0_f32 if peak <= Float32::EPSILON
      -reduction_for(20.0 * ::Math.log10(peak.to_f64))
    end

    private def reduction_for(input_db)
      over = input_db.to_f32 - @threshold_db
      inv_slope = 1_f32 - 1_f32 / @ratio
      if @knee_db > 0_f32 && over > -0.5_f32 * @knee_db && over < 0.5_f32 * @knee_db
        kp = over + 0.5_f32 * @knee_db
        {inv_slope * kp * kp / (2_f32 * @knee_db), 0_f32}.max
      elsif over > 0_f32
        {over * inv_slope, 0_f32}.max
      else
        0_f32
      end
    end
  end
end

class Kino::DSP::ConvolutionReverb
  # Builds a `ConvolutionReverb` from a `Garnet::Audio::Sound` impulse response.
  def self.from_sound(sound : Garnet::Audio::Sound, *, mix : Number = 0.5_f32, normalized : Bool = true) : self
    from_interleaved(sound.samples, 2, mix: mix, normalized: normalized)
  end
end
