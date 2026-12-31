require "./dsp"

module Garnet::Audio
  # In-place radix-2 Cooley-Tukey FFT utilities (allocation-free in hot paths).
  module FFT
    TAU = ::Math::PI * 2.0

    # Transforms *re* and *im* (power-of-two length) in place.
    def self.transform!(re : Slice(Float64), im : Slice(Float64), inverse : Bool = false) : Nil
      size = re.size
      return if size <= 1
      bit_reverse!(re, im, size)
      sign = inverse ? 1.0 : -1.0
      len = 2
      while len <= size
        butterfly_stage!(re, im, size, len, sign)
        len <<= 1
      end
      scale_inverse!(re, im, size) if inverse
    end

    def self.blackman_window(index : Int32, size : Int32) : Float64
      return 0.0 if size <= 0
      phase = TAU * index.to_f64 / size.to_f64
      0.42 - 0.5 * ::Math.cos(phase) + 0.08 * ::Math.cos(2.0 * phase)
    end

    private def self.bit_reverse!(re : Slice(Float64), im : Slice(Float64), size : Int32) : Nil
      rev = 0
      (1...size).each do |idx|
        bit = size >> 1
        while (rev & bit) != 0
          rev ^= bit
          bit >>= 1
        end
        rev ^= bit
        if idx < rev
          re[idx], re[rev] = re[rev], re[idx]
          im[idx], im[rev] = im[rev], im[idx]
        end
      end
    end

    private def self.butterfly_stage!(re : Slice(Float64), im : Slice(Float64),
                                      size : Int32, len : Int32, sign : Float64) : Nil
      half = len >> 1
      angle = sign * TAU / len.to_f64
      wlen_re = ::Math.cos(angle)
      wlen_im = ::Math.sin(angle)
      base = 0
      while base < size
        w_re = 1.0
        w_im = 0.0
        half.times do |step|
          u_re = re[base + step]
          u_im = im[base + step]
          v_re = re[base + step + half] * w_re - im[base + step + half] * w_im
          v_im = re[base + step + half] * w_im + im[base + step + half] * w_re
          re[base + step] = u_re + v_re
          im[base + step] = u_im + v_im
          re[base + step + half] = u_re - v_re
          im[base + step + half] = u_im - v_im
          next_re = w_re * wlen_re - w_im * wlen_im
          w_im = w_re * wlen_im + w_im * wlen_re
          w_re = next_re
        end
        base += len
      end
    end

    private def self.scale_inverse!(re : Slice(Float64), im : Slice(Float64), size : Int32) : Nil
      inv = 1.0 / size.to_f64
      size.times do |idx|
        re[idx] *= inv
        im[idx] *= inv
      end
    end
  end

  # Uniformly partitioned FFT overlap-add stereo convolution reverb.
  #
  # Pre-computes all impulse-response partitions and allocates scratch buffers at
  # construction time so `#process` runs without heap allocations in real-time
  # mixer callbacks.
  class ConvolutionReverb < Effect
    BLOCK_SIZE = 128
    FFT_SIZE   = BLOCK_SIZE * 2

    property mix : Float32
    getter partition_count : Int32
    getter? normalized : Bool

    @ir_re_l : Array(Slice(Float64))
    @ir_im_l : Array(Slice(Float64))
    @ir_re_r : Array(Slice(Float64))
    @ir_im_r : Array(Slice(Float64))
    @fdl_re_l : Array(Slice(Float64))
    @fdl_im_l : Array(Slice(Float64))
    @fdl_re_r : Array(Slice(Float64))
    @fdl_im_r : Array(Slice(Float64))
    @fdl_cursor = 0
    @overlap_l = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @overlap_r = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @in_buf_l = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @in_buf_r = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @out_buf_l = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @out_buf_r = Slice(Float32).new(BLOCK_SIZE, 0_f32)
    @block_pos = 0
    @acc_re = Slice(Float64).new(FFT_SIZE, 0.0)
    @acc_im = Slice(Float64).new(FFT_SIZE, 0.0)

    def initialize(ir_left : Indexable(Float32), ir_right : Indexable(Float32)? = nil,
                   *, mix : Number = 0.5_f32, @normalized : Bool = true)
      @mix = mix.to_f32.clamp(0_f32, 1_f32)
      right = ir_right || ir_left
      length = {ir_left.size, right.size}.max
      @partition_count = length > 0 ? (length + BLOCK_SIZE - 1) // BLOCK_SIZE : 1
      scale = @normalized ? compute_normalization(ir_left, right) : 1.0

      @ir_re_l, @ir_im_l = build_ir_partitions(ir_left, scale)
      @ir_re_r, @ir_im_r = build_ir_partitions(right, scale)
      @fdl_re_l = Array(Slice(Float64)).new(@partition_count) { Slice(Float64).new(FFT_SIZE, 0.0) }
      @fdl_im_l = Array(Slice(Float64)).new(@partition_count) { Slice(Float64).new(FFT_SIZE, 0.0) }
      @fdl_re_r = Array(Slice(Float64)).new(@partition_count) { Slice(Float64).new(FFT_SIZE, 0.0) }
      @fdl_im_r = Array(Slice(Float64)).new(@partition_count) { Slice(Float64).new(FFT_SIZE, 0.0) }
    end

    # Builds a `ConvolutionReverb` from a `Sound` impulse response.
    def self.from_sound(sound : Sound, *, mix : Number = 0.5_f32, normalized : Bool = true) : self
      left = Array(Float32).new(sound.frames) { |frame| sound.sample(frame, 0) }
      right = Array(Float32).new(sound.frames) { |frame| sound.sample(frame, 1) }
      new(left, right, mix: mix, normalized: normalized)
    end

    # Builds an exponentially decaying synthetic stereo hall impulse response.
    def self.synthetic(duration_seconds : Number = 0.6, *, decay : Number = 3.5,
                       sample_rate : Int32 = SAMPLE_RATE, mix : Number = 0.35_f32) : self
      frames = {(duration_seconds.to_f64 * sample_rate).round.to_i, 1}.max
      left = Array(Float32).new(frames)
      right = Array(Float32).new(frames)
      seed = 0x9E3779B9_u32
      frames.times do |idx|
        env = ::Math.exp(-decay.to_f64 * idx.to_f64 / frames.to_f64)
        seed = seed &* 1664525_u32 &+ 1013904223_u32
        nl = ((seed >> 8).to_f64 / 8388608.0 - 1.0)
        seed = seed &* 1664525_u32 &+ 1013904223_u32
        nr = ((seed >> 8).to_f64 / 8388608.0 - 1.0)
        left << (idx == 0 ? 1_f32 : (nl * env * 0.4).to_f32)
        right << (idx == 0 ? 1_f32 : (nr * env * 0.4).to_f32)
      end
      new(left, right, mix: mix, normalized: true)
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      wet = @mix
      dry = 1_f32 - wet
      frames.times do |frame|
        idx = frame * 2
        in_l = buffer[idx]
        in_r = buffer[idx + 1]
        @in_buf_l[@block_pos] = in_l
        @in_buf_r[@block_pos] = in_r
        wet_l = @out_buf_l[@block_pos]
        wet_r = @out_buf_r[@block_pos]
        buffer[idx] = in_l * dry + wet_l * wet
        buffer[idx + 1] = in_r * dry + wet_r * wet
        @block_pos += 1
        if @block_pos == BLOCK_SIZE
          process_partition_block
          @block_pos = 0
        end
      end
    end

    def reset : Nil
      @fdl_cursor = 0
      @block_pos = 0
      @overlap_l.fill(0_f32)
      @overlap_r.fill(0_f32)
      @in_buf_l.fill(0_f32)
      @in_buf_r.fill(0_f32)
      @out_buf_l.fill(0_f32)
      @out_buf_r.fill(0_f32)
      @partition_count.times do |part|
        @fdl_re_l[part].fill(0.0)
        @fdl_im_l[part].fill(0.0)
        @fdl_re_r[part].fill(0.0)
        @fdl_im_r[part].fill(0.0)
      end
    end

    private def process_partition_block : Nil
      slot = @fdl_cursor
      transform_input_block(@in_buf_l, @fdl_re_l[slot], @fdl_im_l[slot])
      transform_input_block(@in_buf_r, @fdl_re_r[slot], @fdl_im_r[slot])
      convolve_channel(@fdl_re_l, @fdl_im_l, @ir_re_l, @ir_im_l, @overlap_l, @out_buf_l, slot)
      convolve_channel(@fdl_re_r, @fdl_im_r, @ir_re_r, @ir_im_r, @overlap_r, @out_buf_r, slot)
      @fdl_cursor = (slot + 1) % @partition_count
    end

    private def transform_input_block(input : Slice(Float32), re : Slice(Float64), im : Slice(Float64)) : Nil
      BLOCK_SIZE.times { |idx| re[idx] = input[idx].to_f64 }
      (BLOCK_SIZE...FFT_SIZE).each { |idx| re[idx] = 0.0 }
      im.fill(0.0)
      FFT.transform!(re, im, inverse: false)
    end

    private def convolve_channel(
      fdl_re : Array(Slice(Float64)), fdl_im : Array(Slice(Float64)),
      ir_re : Array(Slice(Float64)), ir_im : Array(Slice(Float64)),
      overlap : Slice(Float32), output : Slice(Float32), slot : Int32,
    ) : Nil
      @acc_re.fill(0.0)
      @acc_im.fill(0.0)
      @partition_count.times do |part|
        fdl_idx = (slot - part + @partition_count) % @partition_count
        x_re = fdl_re[fdl_idx]
        x_im = fdl_im[fdl_idx]
        h_re = ir_re[part]
        h_im = ir_im[part]
        FFT_SIZE.times do |bin|
          @acc_re[bin] += x_re[bin] * h_re[bin] - x_im[bin] * h_im[bin]
          @acc_im[bin] += x_re[bin] * h_im[bin] + x_im[bin] * h_re[bin]
        end
      end
      FFT.transform!(@acc_re, @acc_im, inverse: true)
      BLOCK_SIZE.times do |idx|
        output[idx] = @acc_re[idx].to_f32 + overlap[idx]
        overlap[idx] = @acc_re[BLOCK_SIZE + idx].to_f32
      end
    end

    private def compute_normalization(left : Indexable(Float32), right : Indexable(Float32)) : Float64
      energy = 0.0
      left.each { |sample| energy += sample.to_f64 * sample.to_f64 }
      right.each { |sample| energy += sample.to_f64 * sample.to_f64 }
      count = left.size + right.size
      return 1.0 if count == 0 || energy <= 1e-12
      rms = ::Math.sqrt(energy / count.to_f64)
      rms > 1e-6 ? {0.125 / rms, 4.0}.min : 1.0
    end

    private def build_ir_partitions(samples : Indexable(Float32), scale : Float64)
      re_parts = Array(Slice(Float64)).new(@partition_count)
      im_parts = Array(Slice(Float64)).new(@partition_count)
      @partition_count.times do |part|
        re = Slice(Float64).new(FFT_SIZE, 0.0)
        im = Slice(Float64).new(FFT_SIZE, 0.0)
        base = part * BLOCK_SIZE
        BLOCK_SIZE.times do |idx|
          pos = base + idx
          break if pos >= samples.size
          re[idx] = samples[pos].to_f64 * scale
        end
        FFT.transform!(re, im, inverse: false)
        re_parts << re
        im_parts << im
      end
      {re_parts, im_parts}
    end
  end

  # Physically-modeled spherical-head HRTF stereo panner (Woodworth-Schlosberg
  # ITD fractional delay + Brown-Duda head-shadowing ILD shelf filter + elevation
  # and front/back spectral cues). Allocation-free in `#process`.
  class HrtfPanner < Effect
    HEAD_RADIUS    = 0.0875
    SPEED_OF_SOUND =  343.0
    MAX_DELAY_BUF  =    128
    FRAC_PI_2      = (::Math::PI * 0.5).to_f32
    FRAC_PI_4      = (::Math::PI * 0.25).to_f32

    # Azimuth in radians (`0` front, `+pi/2` right, `-pi/2` left).
    property azimuth : Float32
    # Elevation in radians (`[-pi/2, +pi/2]`).
    property elevation : Float32
    # Linear distance/cone attenuation gain (`0..1`).
    property distance_gain : Float32

    @delay_l = Slice(Float32).new(MAX_DELAY_BUF, 0_f32)
    @delay_r = Slice(Float32).new(MAX_DELAY_BUF, 0_f32)
    @write_idx = 0
    @x1_l = 0_f32
    @y1_l = 0_f32
    @x1_r = 0_f32
    @y1_r = 0_f32

    def initialize(azimuth : Number = 0_f32, elevation : Number = 0_f32, distance_gain : Number = 1_f32)
      @azimuth = azimuth.to_f32
      @elevation = elevation.to_f32
      @distance_gain = distance_gain.to_f32.clamp(0_f32, 1_f32)
    end

    # Sets `#azimuth` and `#elevation` from a listener-relative vector (`+X` right, `+Y` up, `-Z` forward).
    def set_direction(dx : Number, dy : Number, dz : Number) : Nil
      fx, fy, fz = dx.to_f64, dy.to_f64, dz.to_f64
      horiz = ::Math.hypot(fx, fz)
      if horiz <= 1e-12
        @azimuth = 0_f32
        @elevation = fy.abs <= 1e-12 ? 0_f32 : (fy >= 0.0 ? FRAC_PI_2 : -FRAC_PI_2)
      else
        @azimuth = ::Math.atan2(fx, -fz).to_f32
        @elevation = ::Math.atan2(fy, horiz).to_f32
      end
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      rate = {sample_rate.to_f64, 1.0}.max
      folded = fold_front(@azimuth)
      theta = folded.abs.to_f64
      itd_samples = ((HEAD_RADIUS / SPEED_OF_SOUND) * (theta + ::Math.sin(theta)) * rate)
        .clamp(0.0, (MAX_DELAY_BUF - 2).to_f64)
      delay_l = folded > 0_f32 ? itd_samples : 0.0
      delay_r = folded < 0_f32 ? itd_samples : 0.0
      elev_boost = (1.0 + 0.08 * ::Math.sin(@elevation.to_f64) + 0.05 * ::Math.cos(@azimuth.to_f64)).to_f32
      alpha_l = (1.0 + ::Math.cos(@azimuth.to_f64 + ::Math::PI * 0.5)) * 0.5
      alpha_r = (1.0 + ::Math.cos(@azimuth.to_f64 - ::Math::PI * 0.5)) * 0.5
      pan = (folded / FRAC_PI_2).clamp(-1_f32, 1_f32)
      ild_l = (::Math.cos((pan + 1_f32) * FRAC_PI_4) * 1.15).to_f32
      ild_r = (::Math.sin((pan + 1_f32) * FRAC_PI_4) * 1.15).to_f32
      gain = @distance_gain

      frames.times do |frame|
        idx = frame * 2
        in_l = buffer[idx] * gain
        in_r = buffer[idx + 1] * gain
        filt_l = brown_duda_l(in_l, alpha_l, rate) * elev_boost
        filt_r = brown_duda_r(in_r, alpha_r, rate) * elev_boost
        @delay_l[@write_idx] = filt_l
        @delay_r[@write_idx] = filt_r
        out_l = read_delay(@delay_l, delay_l)
        out_r = read_delay(@delay_r, delay_r)
        @write_idx = (@write_idx + 1) % MAX_DELAY_BUF
        buffer[idx] = out_l * ild_l
        buffer[idx + 1] = out_r * ild_r
      end
    end

    def reset : Nil
      @delay_l.fill(0_f32)
      @delay_r.fill(0_f32)
      @write_idx = 0
      @x1_l = @y1_l = @x1_r = @y1_r = 0_f32
    end

    private def fold_front(angle : Float32) : Float32
      pi = ::Math::PI.to_f32
      if angle < -FRAC_PI_2
        -pi - angle
      elsif angle > FRAC_PI_2
        pi - angle
      else
        angle
      end
    end

    private def brown_duda_l(sample : Float32, alpha : Float64, rate : Float64) : Float32
      out = brown_duda_step(sample, @x1_l, @y1_l, alpha, rate)
      @x1_l = sample
      @y1_l = out
      out
    end

    private def brown_duda_r(sample : Float32, alpha : Float64, rate : Float64) : Float32
      out = brown_duda_step(sample, @x1_r, @y1_r, alpha, rate)
      @x1_r = sample
      @y1_r = out
      out
    end

    private def brown_duda_step(sample : Float32, x1 : Float32, y1 : Float32,
                                alpha : Float64, rate : Float64) : Float32
      alpha_eff = 0.1 + 1.9 * alpha
      beta = (2.0 * SPEED_OF_SOUND / HEAD_RADIUS) / rate
      denom = 1.0 + beta
      b0 = (alpha_eff + beta) / denom
      b1 = (beta - alpha_eff) / denom
      a1 = (beta - 1.0) / denom
      ((b0 * sample.to_f64 + b1 * x1.to_f64 - a1 * y1.to_f64) * 0.65).to_f32
    end

    private def read_delay(buf : Slice(Float32), delay_samples : Float64) : Float32
      return buf[@write_idx] if delay_samples <= 1e-12
      base = delay_samples.floor.to_i
      frac = (delay_samples - base.to_f64).to_f32
      idx0 = (@write_idx + MAX_DELAY_BUF - base) % MAX_DELAY_BUF
      idx1 = (@write_idx + MAX_DELAY_BUF - base - 1) % MAX_DELAY_BUF
      buf[idx0] + (buf[idx1] - buf[idx0]) * frac
    end
  end

  # Pass-through Blackman-windowed FFT spectrum analyzer bus insert.
  # Records mono-summed time-domain samples without allocating during `#process`
  # and computes smoothed magnitude spectra in dB on demand.
  class SpectrumAnalyzer < Effect
    getter fft_size : Int32
    property min_decibels : Float32
    property max_decibels : Float32
    property smoothing : Float32

    @ring : Slice(Float32)
    @previous : Slice(Float32)
    @spectrum_db : Slice(Float32)
    @re : Slice(Float64)
    @im : Slice(Float64)
    @window : Slice(Float64)
    @cursor = 0
    @filled = false
    @dirty = true

    def initialize(fft_size : Int32 = 1024, *, min_decibels : Number = -100_f32,
                   max_decibels : Number = -30_f32, smoothing : Number = 0.8_f32)
      size = next_power_of_two(fft_size.clamp(32, 16_384))
      @fft_size = size
      @min_decibels = min_decibels.to_f32
      @max_decibels = max_decibels.to_f32
      @smoothing = smoothing.to_f32.clamp(0_f32, 0.999_f32)
      @ring = Slice(Float32).new(size, 0_f32)
      @previous = Slice(Float32).new(size // 2, 0_f32)
      @spectrum_db = Slice(Float32).new(size // 2, -Float32::INFINITY)
      @re = Slice(Float64).new(size, 0.0)
      @im = Slice(Float64).new(size, 0.0)
      @window = Slice(Float64).new(size) { |idx| FFT.blackman_window(idx, size) }
    end

    def bin_count : Int32
      @fft_size // 2
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      size = @fft_size
      frames.times do |frame|
        idx = frame * 2
        mono = (buffer[idx] + buffer[idx + 1]) * 0.5_f32
        @ring[@cursor] = mono
        @cursor += 1
        if @cursor == size
          @cursor = 0
          @filled = true
        end
      end
      @dirty = true if frames > 0
    end

    def reset : Nil
      @ring.fill(0_f32)
      @previous.fill(0_f32)
      @spectrum_db.fill(-Float32::INFINITY)
      @cursor = 0
      @filled = false
      @dirty = true
    end

    # Returns the smoothed magnitude spectrum in dB (`#bin_count` values).
    def frequency_data : Array(Float32)
      recompute! if @dirty
      Array(Float32).new(@spectrum_db.size) { |idx| @spectrum_db[idx] }
    end

    # Returns normalized `0..255` spectrum bytes scaled between `#min_decibels` and `#max_decibels`.
    def byte_frequency_data : Bytes
      recompute! if @dirty
      span = @max_decibels - @min_decibels
      Bytes.new(@spectrum_db.size) do |idx|
        if span <= 0_f32
          0_u8
        else
          (((@spectrum_db[idx] - @min_decibels) / span).clamp(0_f32, 1_f32) * 255_f32).floor.to_u8
        end
      end
    end

    # Peak absolute amplitude across the captured ring buffer.
    def peak : Float32
      count = @filled ? @fft_size : @cursor
      max_val = 0_f32
      count.times do |idx|
        val = @ring[idx].abs.to_f32
        max_val = val if val > max_val
      end
      max_val
    end

    # Root-mean-square amplitude across the captured ring buffer.
    def rms : Float32
      count = @filled ? @fft_size : @cursor
      return 0_f32 if count == 0
      sum = 0.0
      count.times do |idx|
        sample = @ring[idx].to_f64
        sum += sample * sample
      end
      ::Math.sqrt(sum / count.to_f64).to_f32
    end

    private def recompute! : Nil
      size = @fft_size
      start = @filled ? @cursor : 0
      size.times do |idx|
        sample = @ring[(start + idx) % size].to_f64
        @re[idx] = sample * @window[idx]
        @im[idx] = 0.0
      end
      FFT.transform!(@re, @im, inverse: false)

      bins = size // 2
      inv = 1.0 / size.to_f64
      smooth = @smoothing
      bins.times do |bin|
        mag = (::Math.hypot(@re[bin], @im[bin]) * inv).to_f32
        val = @previous[bin] * smooth + mag * (1_f32 - smooth)
        @previous[bin] = val
        @spectrum_db[bin] = (20.0 * ::Math.log10({val.to_f64, 1e-12}.max)).to_f32
      end
      @dirty = false
    end

    private def next_power_of_two(value : Int32) : Int32
      pow = 32
      while pow < value
        pow <<= 1
      end
      pow
    end
  end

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

  # Arbitrary transfer-curve waveshaper with optional 2x / 4x oversampling and
  # symmetric windowed-sinc FIR decimation to suppress aliased harmonics.
  class WaveShaperEffect < Effect
    enum Oversample
      None
      X2
      X4
    end

    private DECIMATE_2X = StaticArray[0.03125_f32, 0.15625_f32, 0.3125_f32, 0.3125_f32, 0.15625_f32, 0.03125_f32]
    private DECIMATE_4X = StaticArray[
      0.015625_f32, 0.046875_f32, 0.09375_f32, 0.15625_f32,
      0.1875_f32, 0.1875_f32, 0.15625_f32, 0.09375_f32,
      0.046875_f32, 0.015625_f32,
    ]

    getter curve : Slice(Float32)
    property oversample : Oversample
    property mix : Float32

    @prev_l = 0_f32
    @prev_r = 0_f32
    @hist_l = StaticArray(Float32, 10).new(0_f32)
    @hist_r = StaticArray(Float32, 10).new(0_f32)

    def initialize(curve : Indexable(Float32), *, @oversample : Oversample = Oversample::X2, mix : Number = 1_f32)
      raise ArgumentError.new("WaveShaperEffect curve must have at least 2 samples") if curve.size < 2
      @curve = Slice(Float32).new(curve.size) { |idx| curve[idx] }
      @mix = mix.to_f32.clamp(0_f32, 1_f32)
    end

    # Builds a smooth `tanh(drive * x)` saturation curve.
    def self.tanh(drive : Number = 4.0, *, table_size : Int32 = 257,
                  oversample : Oversample = Oversample::X2, mix : Number = 1_f32) : self
      size = {table_size, 2}.max
      amount = {drive.to_f64, 0.01}.max
      norm = ::Math.tanh(amount)
      curve = Array(Float32).new(size) do |idx|
        x = (idx.to_f64 / (size - 1).to_f64) * 2.0 - 1.0
        (::Math.tanh(x * amount) / norm).to_f32
      end
      new(curve, oversample: oversample, mix: mix)
    end

    def process(buffer : Slice(Float32), sample_rate : Int32) : Nil
      return if @bypassed
      frames = buffer.size // 2
      wet = @mix
      dry = 1_f32 - wet
      frames.times do |frame|
        idx = frame * 2
        in_l = buffer[idx]
        in_r = buffer[idx + 1]
        shaped_l = shape_channel(in_l, @prev_l, pointerof(@hist_l))
        shaped_r = shape_channel(in_r, @prev_r, pointerof(@hist_r))
        @prev_l = in_l
        @prev_r = in_r
        buffer[idx] = in_l * dry + shaped_l * wet
        buffer[idx + 1] = in_r * dry + shaped_r * wet
      end
    end

    def reset : Nil
      @prev_l = @prev_r = 0_f32
      @hist_l = StaticArray(Float32, 10).new(0_f32)
      @hist_r = StaticArray(Float32, 10).new(0_f32)
    end

    private def shape_channel(sample : Float32, prev : Float32, hist_ptr : Pointer(StaticArray(Float32, 10))) : Float32
      case @oversample
      in .none?
        lookup_curve(sample)
      in .x2?
        process_oversampled(sample, prev, hist_ptr, 2, DECIMATE_2X.to_slice)
      in .x4?
        process_oversampled(sample, prev, hist_ptr, 4, DECIMATE_4X.to_slice)
      end
    end

    private def process_oversampled(sample : Float32, prev : Float32,
                                    hist_ptr : Pointer(StaticArray(Float32, 10)),
                                    factor : Int32, taps : Slice(Float32)) : Float32
      hist = hist_ptr.value
      factor.times do |step|
        frac = (step + 1).to_f32 / factor.to_f32
        up = prev + (sample - prev) * frac
        shaped = lookup_curve(up)
        pos = 9
        while pos > 0
          hist[pos] = hist[pos - 1]
          pos -= 1
        end
        hist[0] = shaped
      end
      hist_ptr.value = hist
      acc = 0_f32
      taps.size.times { |idx| acc += hist[idx] * taps[idx] }
      acc
    end

    private def lookup_curve(sample : Float32) : Float32
      clamped = sample.clamp(-1_f32, 1_f32)
      pos = (clamped + 1_f32) * 0.5_f32 * (@curve.size - 1).to_f32
      idx = pos.floor.to_i.clamp(0, @curve.size - 2)
      frac = pos - idx.to_f32
      @curve[idx] + (@curve[idx + 1] - @curve[idx]) * frac
    end
  end
end
