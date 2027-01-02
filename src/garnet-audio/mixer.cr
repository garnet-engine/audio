module Garnet::Audio
  record Bus, mixer_id : UInt64, index : Int32
  record Voice, mixer_id : UInt64, serial : UInt64

  # Half-open range of frames at the mixer sample rate, after resampling.
  struct StreamRegion
    getter first : Int64, limit : Int64

    def initialize(first : Int, limit : Int)
      @first = first.to_i64
      @limit = limit.to_i64
      raise ArgumentError.new("Invalid stream region") unless 0 <= @first < @limit
    end
  end

  record SendTrack, from_bus : Bus, to_bus : Bus, gain : Float32, pre_fader : Bool = false

  # A subscription to one bus. Keep the handle to detach it with Mixer#remove_tap.
  class BusTap
    getter bus : Bus
    getter? pre_fader : Bool

    def initialize(@bus : Bus, @pre_fader : Bool, @listener : Proc(Slice(Float32), UInt64, Nil))
    end

    def deliver(samples : Slice(Float32), clock : UInt64) : Nil
      @listener.call(Slice.new(samples.to_unsafe, samples.size, read_only: true), clock)
    end
  end

  enum CompletionKind
    Finished
    Stopped
    Failed
    # Never started: an `Output#play_at` cue no listener heard, or one that
    # found no free voice or hit its voice limit.
    Skipped
  end
  record Completion, voice : Voice, kind : CompletionKind, sample_frame : UInt64, error : String? = nil

  # Single-owner mixer with an explicit output sample clock, musical clocks,
  # modulators, parameter tweens, aux send buses, and custom `SoundSource` playback.
  class Mixer
    private class SendRoute
      getter target : Int32
      getter gain_param : Parameter
      property? pre_fader : Bool

      def initialize(@target : Int32, gain : Float32, @pre_fader : Bool)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
      end

      def gain : Float32
        @gain_param.value.to_f32
      end
    end

    private class Ducker
      getter source : Int32
      getter gain = 1.0
      @attack : Float64
      @release : Float64

      def initialize(@source : Int32, config : DuckConfig, rate : Int32)
        @threshold = 10.0**(config.threshold_db / 20.0)
        @floor = 10.0**(-config.depth_db / 20.0)
        @attack = coefficient(config.attack_ms, rate)
        @release = coefficient(config.release_ms, rate)
      end

      private def coefficient(ms, rate) : Float64
        ms.zero? ? 0.0 : ::Math.exp(-1000.0 / (ms * rate))
      end

      def process(samples, key)
        index = 0
        while index < samples.size
          high = {key[index].abs, key[index + 1].abs}.max >= @threshold
          target = high ? @floor : 1.0
          @gain = target + (high ? @attack : @release) * (@gain - target)
          factor = @gain.to_f32
          samples[index] *= factor
          samples[index + 1] *= factor
          index += 2
        end
      end
    end

    private class Group
      getter parent : Int32
      property clip_priority : Int32
      property clip_weight = 1_f32
      property? soloed = false
      property? solo_input = true
      property? solo_output = true
      getter gain_param : Parameter
      getter effects = [] of Effect
      getter sends = [] of SendRoute
      getter detectors = [] of Int32
      property duck : Ducker?
      getter taps = [] of BusTap

      def notify_taps(samples, clock, *, pre_fader)
        return if taps.empty? || samples.empty?
        taps.each do |tap|
          tap.deliver(samples, clock) if tap.pre_fader? == pre_fader
        end
      end

      # A route is open if it has passed through a solo or will reach one.
      def routes_to?(target)
        @solo_output || target.solo_input?
      end

      def each_audio_target(&)
        yield @parent if @parent >= 0
        @sends.each { |route| yield route.target }
      end

      # Audio and control edges both determine processing order.
      def each_target(&)
        each_audio_target { |target| yield target }
        @detectors.each { |target| yield target }
      end

      property meter : BusMeter = BusMeter.new
      property buffer : Slice(Float32) = Slice(Float32).empty

      def initialize(@parent : Int32, gain : Float32, @clip_priority : Int32 = 0)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
      end

      def gain : Float32
        @gain_param.value.to_f32
      end

      def ensure_buffer(size : Int32) : Slice(Float32)
        if @buffer.size < size
          @buffer = Slice(Float32).new(size, 0_f32)
        end
        slice = @buffer[0, size]
        slice.fill(0_f32)
        slice
      end

      def find_send(target : Int32) : SendRoute?
        @sends.find { |route| route.target == target }
      end
    end

    private module Occlusion
      getter occlusion_param = Parameter.new(0.0, min: 0.0, max: 1.0)
      @occ_l = 0_f32
      @occ_r = 0_f32

      def filter(sample_l, sample_r, occlusion, rate)
        if occlusion > 1e-4_f32
          occ_gain, cutoff = Audio.occlusion_params(occlusion)
          alpha = (1.0 - ::Math.exp(-2.0 * ::Math::PI * cutoff / rate.to_f64)).to_f32.clamp(0_f32, 1_f32)
          @occ_l += (sample_l - @occ_l) * alpha
          @occ_r += (sample_r - @occ_r) * alpha
          sample_l = @occ_l * occ_gain
          sample_r = @occ_r * occ_gain
        else
          @occ_l = sample_l
          @occ_r = sample_r
        end
        {sample_l, sample_r}
      end
    end

    # Independent of gain automation so a spatial update cannot cancel a fade.
    private record BankRelease, finish : UInt64, frames : UInt64 do
      def self.apply(gain, frame, fade) : Float32
        return gain unless fade
        gain * ((fade.finish - frame) / fade.frames).to_f32
      end
    end

    private class Playback
      include Occlusion
      getter sound : Sound, bus : Int32
      property release : BankRelease?
      getter? notify : Bool
      getter priority : Int32?
      getter? virtual = false

      def virtual=(value : Bool)
        if value && !@virtual
          @occ_l = @occ_r = 0_f32
        end
        @virtual = value
      end

      getter loop_frames : Tuple(Int32, Int32)?
      getter gain_param : Parameter
      getter pitch_param : Parameter
      getter pan_param : Parameter
      property start : UInt64
      property pending_clock : ClockTime?
      # Store source position in units of 1 / mixer sample rate.
      # A 44.1 kHz voice advances by 44100 exact units at normal pitch.
      property phase = 0_f64

      def initialize(@sound : Sound, @bus : Int32, @start : UInt64, gain : Float32,
                     pitch : Float32, pan : Float32, @loop_frames : Tuple(Int32, Int32)?,
                     @pending_clock : ClockTime? = nil, @notify : Bool = true, @priority : Int32? = nil)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
        @pitch_param = Parameter.new(pitch.to_f64, min: 0.001, max: 64.0)
        @pan_param = Parameter.new(pan.to_f64, min: -1.0, max: 1.0)
      end

      def limit : Int32
        @loop_frames.try(&.[1]) || @sound.frames
      end
    end

    private class Streaming
      include Occlusion
      getter pitch_param = Parameter.new(1.0, min: 0.001, max: 64.0)
      property release : BankRelease?
      property pattern : BankPlayback?
      @current : Tuple(Float32, Float32)?
      @following : Tuple(Float32, Float32)?
      @fraction = 0.0
      @region : StreamRegion?
      getter bus : Int32, error : String?
      getter gain_param : Parameter
      getter pan_param : Parameter
      property start : UInt64
      property pending_clock : ClockTime?
      @decoder : Kino::Audio::Decoder? = nil
      @owned_io : IO? = nil
      # The mixer owner: stream decoders are only touched on that thread.
      @owner = Thread.current
      @buffer : Slice(Float32)
      @count = 0
      @cursor = 0

      def initialize(io : IO, rate : Int32, @bus : Int32, @start : UInt64, gain : Float32, pan : Float32,
                     @loop : Bool, buffer_frames : Int32, owns_io : Bool = false, @pending_clock : ClockTime? = nil, @region = nil)
        raise ArgumentError.new("Invalid streaming buffer size") unless (1..65_536).includes?(buffer_frames)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
        @pan_param = Parameter.new(pan.to_f64, min: -1.0, max: 1.0)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        @owned_io = owns_io ? io : nil
        begin
          @decoder = open_decoder(io, rate)
        rescue ex : Kino::Audio::Error | IO::Error
          io.close if owns_io
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{ex.message}")
        end
      end

      def initialize(path : String, rate : Int32, @bus : Int32, @start : UInt64, gain : Float32, pan : Float32,
                     @loop : Bool, buffer_frames : Int32, @pending_clock : ClockTime? = nil, @region = nil)
        unless (1..65_536).includes?(buffer_frames) && !path.includes?('\0')
          raise ArgumentError.new("Invalid streaming path or buffer size")
        end
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
        @pan_param = Parameter.new(pan.to_f64, min: -1.0, max: 1.0)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        file = begin
          File.open(path, "rb")
        rescue ex : IO::Error
          raise Error.new("Could not open audio stream: #{path} (#{ex.message})")
        end
        @owned_io = file
        begin
          @decoder = open_decoder(file, rate)
        rescue ex : Kino::Audio::Error | IO::Error
          file.close
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{path} (#{ex.message})")
        end
      end

      # Decodes from an in-memory copy of *encoded* via `Kino::Audio::Decoder`.
      def initialize(encoded : Bytes, rate : Int32, @bus : Int32, @start : UInt64, gain : Float32, pan : Float32,
                     @loop : Bool, buffer_frames : Int32, @pending_clock : ClockTime? = nil, @region = nil)
        raise ArgumentError.new("Invalid streaming buffer size") unless (1..65_536).includes?(buffer_frames)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
        @pan_param = Parameter.new(pan.to_f64, min: -1.0, max: 1.0)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        mem = IO::Memory.new(encoded.dup, writeable: false)
        @owned_io = mem
        begin
          @decoder = open_decoder(mem, rate)
        rescue ex : Kino::Audio::Error | IO::Error
          mem.close
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{ex.message}")
        end
      end

      private def open_decoder(io, rate)
        decoder = Kino::Audio::Decoder.new(io, sample_rate: rate, channels: 2)
        if (region = @region) && region.first > 0
          decoder.seek(region.first)
        end
        decoder
      end

      def seek(frame : Int) : Nil
        raise ArgumentError.new("Negative audio seek") if frame < 0
        if (region = @region) && !(region.first <= frame < region.limit)
          raise ArgumentError.new("Seek outside stream region")
        end
        reposition(frame)
        @current = @following = nil
        @fraction = 0.0
      end

      private def reposition(frame)
        dec = @decoder || raise Error.new("Audio stream is closed")
        dec.seek(frame.to_i64)
        @count = @cursor = 0
      rescue ex : Kino::Audio::Error | IO::Error
        raise Error.new("Could not seek audio stream: #{ex.message}")
      end

      def mix(output : Slice(Float32), first : Int32, frames : Int32, sample_clock : UInt64,
              clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Int32?
        if @current || @pitch_param.automated? || @pitch_param.value != 1
          mix_pitched(output, first, frames, sample_clock, clocks, modulators)
        else
          mix_unpitched(output, first, frames, sample_clock, clocks, modulators)
        end
      end

      private def mix_unpitched(output, first, frames, sample_clock, clocks, modulators) : Int32?
        offset = first
        automated = @release || @gain_param.automated? || @pan_param.automated? ||
                    @occlusion_param.automated? || @occlusion_param.value > 1e-4
        const_left, const_right = pan_gains(@gain_param.value.to_f32, @pan_param.value.to_f32)
        while offset < frames
          if @cursor == @count
            return offset unless refill
          end
          count = {@count - @cursor, frames - offset}.min
          if automated
            mix_automated(output, offset, count, sample_clock, clocks, modulators)
          else
            mix_constant(output, offset, count, const_left, const_right)
          end
          @cursor += count
          offset += count
          return offset if region_finished?
        end
        nil
      rescue error : Error
        @error = error.message
        offset || first
      end

      def close : Nil
        @decoder = nil
        if io = @owned_io
          @owned_io = nil
          io.close unless io.closed?
        end
      end

      # Leak backstop for a mixer dropped without `Mixer#close`: defers closing
      # any owned stream resource to the mixer owner thread.
      def finalize
        return if @decoder.nil? && @owned_io.nil?
        @decoder = nil
        io = @owned_io
        @owned_io = nil
        Garnet::ReleaseQueue.for(@owner).enqueue do
          io.close if io && !io.closed?
        end
      end

      private def region_finished? : Bool
        return false if @loop || @cursor < @count
        region = @region || return false
        @decoder.try(&.current_frame) == region.limit
      end

      {% if flag?(:garnet_profile) %}
        getter read_frames = 0_i64
        getter read_time = Time::Span.zero

        def buffer_bytes : Int64
          @buffer.size.to_i64 * sizeof(Float32)
        end
      {% end %}

      private def refill : Bool
        fill
        return true if @count > 0
        return false unless @loop
        reposition(@region.try(&.first) || 0_i64)
        fill
        @count > 0
      end

      # Keep the bracketing stereo frames across blocks. A refill may wrap
      # to a region start or replace even a single-frame decoder buffer.
      private def read_frame
        return unless @cursor < @count || refill
        index = @cursor * 2
        @cursor += 1
        {@buffer[index], @buffer[index + 1]}
      end

      private def advance_input(pitch)
        @fraction += pitch
        while @fraction >= 1
          @fraction -= 1
          @current = @following
          return false unless @current
          @following = read_frame
        end
        true
      end

      private def mix_pitched(output, offset, frames, clock, clocks, modulators) : Int32?
        rate = @decoder.try(&.sample_rate) || raise Error.new("Audio stream is closed")
        unless @current
          @current = read_frame
          @following = read_frame if @current
        end
        while offset < frames
          current = @current || return offset
          following = @following || current
          fraction = @fraction.to_f32
          left = current[0] + (following[0] - current[0]) * fraction
          right = current[1] + (following[1] - current[1]) * fraction
          at = clock + offset.to_u64
          amount = @occlusion_param.sample(offset, at, clocks, modulators).to_f32
          left, right = filter(left, right, amount, rate)
          gain = @gain_param.sample(offset, at, clocks, modulators).to_f32
          gain = BankRelease.apply(gain, at, @release)
          pan = @pan_param.sample(offset, at, clocks, modulators).to_f32
          l_gain, r_gain = pan_gains(gain, pan)
          output[offset * 2] += left * l_gain
          output[offset * 2 + 1] += right * r_gain
          pitch = @pitch_param.sample(offset, at, clocks, modulators)
          offset += 1
          return offset unless advance_input(pitch)
        end
        nil
      rescue error : Error
        @error = error.message
        offset
      end

      private def mix_constant(output : Slice(Float32), offset : Int32, count : Int32,
                               left : Float32, right : Float32) : Nil
        count.times do |index|
          input = (@cursor + index) * 2
          destination = (offset + index) * 2
          output[destination] += @buffer[input] * left
          output[destination + 1] += @buffer[input + 1] * right
        end
        last = (@cursor + count - 1) * 2
        @occ_l = @buffer[last]
        @occ_r = @buffer[last + 1]
      end

      private def mix_automated(output : Slice(Float32), offset : Int32, count : Int32,
                                sample_clock : UInt64, clocks : Hash(ClockId, Clock),
                                modulators : Hash(ModulatorId, Modulator)) : Nil
        rate = @decoder.try(&.sample_rate) || raise Error.new("Audio stream is closed")
        count.times do |index|
          frame_idx = offset + index
          frame_clock = sample_clock + frame_idx.to_u64
          gain = @gain_param.sample(frame_idx, frame_clock, clocks, modulators).to_f32
          gain = BankRelease.apply(gain, frame_clock, @release)
          pan = @pan_param.sample(frame_idx, frame_clock, clocks, modulators).to_f32
          left, right = pan_gains(gain, pan)
          input = (@cursor + index) * 2
          destination = frame_idx * 2
          amount = @occlusion_param.sample(frame_idx, frame_clock, clocks, modulators).to_f32
          l, r = filter(@buffer[input], @buffer[input + 1], amount, rate)
          output[destination] += l * left
          output[destination + 1] += r * right
        end
      end

      private def pan_gains(gain : Float32, pan : Float32) : Tuple(Float32, Float32)
        {gain * (1_f32 - {pan, 0_f32}.max), gain * (1_f32 + {pan, 0_f32}.min)}
      end

      private def fill : Nil
        dec = @decoder || raise Error.new("Audio stream is closed")
        frames = @buffer.size // 2
        if region = @region
          frames = {frames, region.limit - dec.current_frame}.min.to_i
        end
        {% if flag?(:garnet_profile) %}
          started = Time.instant
        {% end %}
        @count = frames > 0 ? dec.read(@buffer[0, frames * 2]) : 0
        {% if flag?(:garnet_profile) %}
          @read_time += Time.instant - started
          @read_frames += @count
        {% end %}
        @cursor = 0
      rescue ex : Kino::Audio::Error | IO::Error
        raise Error.new("Could not read audio stream: #{ex.message}")
      end
    end

    private class SourcePlayback
      RESAMPLE_CHUNK = 512

      getter source : SoundSource, bus : Int32, error : String?
      getter gain_param : Parameter
      getter pitch_param : Parameter
      getter pan_param : Parameter
      property start : UInt64
      property pending_clock : ClockTime?

      @scratch : Slice(Float32) = Slice(Float32).empty
      @resample_buf : Slice(Float32) = Slice(Float32).new((RESAMPLE_CHUNK + 1) * 2, 0_f32)
      @resample_count = 0
      @resample_cursor = 0.0
      @source_eof = false
      @closed = false

      def initialize(@source : SoundSource, @bus : Int32, @start : UInt64, gain : Float32,
                     pitch : Float32, pan : Float32, @pending_clock : ClockTime? = nil)
        @gain_param = Parameter.new(gain.to_f64, min: 0.0, max: 1.0)
        @pitch_param = Parameter.new(pitch.to_f64, min: 0.001, max: 64.0)
        @pan_param = Parameter.new(pan.to_f64, min: -1.0, max: 1.0)
      end

      def seek(frame : Int32) : Nil
        raise ArgumentError.new("Negative audio seek") if frame < 0
        unless @source.seek(frame.to_i64)
          raise Error.new("Audio source does not support seeking")
        end
        @resample_count = 0
        @resample_cursor = 0.0
        @source_eof = false
      end

      def close : Nil
        return if @closed
        @closed = true
        @source.close
      end

      def mix(output : Slice(Float32), first : Int32, frames : Int32, sample_rate : Int32,
              sample_clock : UInt64, clocks : Hash(ClockId, Clock),
              modulators : Hash(ModulatorId, Modulator)) : Int32?
        if !@pitch_param.automated? && @pitch_param.value == 1.0 && @resample_count == 0
          mix_direct(output, first, frames, sample_rate, sample_clock, clocks, modulators)
        else
          mix_resampled(output, first, frames, sample_rate, sample_clock, clocks, modulators)
        end
      rescue ex : Exception
        @error = ex.message || "SoundSource render failed"
        first
      end

      private def mix_direct(output : Slice(Float32), first : Int32, frames : Int32, sample_rate : Int32,
                             sample_clock : UInt64, clocks : Hash(ClockId, Clock),
                             modulators : Hash(ModulatorId, Modulator)) : Int32?
        offset = first
        while offset < frames
          needed = frames - offset
          slice = ensure_scratch(needed * 2)
          written = @source.render(slice, sample_rate).clamp(0, needed)
          accumulate_slice(output, slice, offset, written, sample_clock, clocks, modulators) if written > 0
          offset += written
          if written == 0
            return @source.finished? ? offset : nil
          end
          return offset if @source.finished?
        end
        nil
      end

      private def mix_resampled(output : Slice(Float32), first : Int32, frames : Int32, sample_rate : Int32,
                                sample_clock : UInt64, clocks : Hash(ClockId, Clock),
                                modulators : Hash(ModulatorId, Modulator)) : Int32?
        offset = first
        while offset < frames
          unless ensure_resample_ready(sample_rate)
            return @source_eof ? offset : nil
          end
          frame_clock = sample_clock + offset.to_u64
          gain = @gain_param.sample(offset, frame_clock, clocks, modulators).to_f32
          pan = @pan_param.sample(offset, frame_clock, clocks, modulators).to_f32
          pitch = @pitch_param.sample(offset, frame_clock, clocks, modulators)
          write_resampled_frame(output, offset, gain, pan)
          offset += 1
          @resample_cursor += pitch
        end
        nil
      end

      private def ensure_resample_ready(sample_rate : Int32) : Bool
        while @resample_cursor + 1.0 >= @resample_count
          return false if @source_eof
          pull_resample_chunk(sample_rate)
          return false if @resample_cursor >= @resample_count
        end
        true
      end

      private def pull_resample_chunk(sample_rate : Int32) : Nil
        carry = 0
        if @resample_count > 0 && @resample_cursor < @resample_count
          base = @resample_cursor.to_i
          carry = @resample_count - base
          carry.times do |idx|
            @resample_buf[idx * 2] = @resample_buf[(base + idx) * 2]
            @resample_buf[idx * 2 + 1] = @resample_buf[(base + idx) * 2 + 1]
          end
          @resample_cursor -= base
        else
          @resample_cursor = 0.0
        end

        space = RESAMPLE_CHUNK + 1 - carry
        dest = @resample_buf[carry * 2, space * 2]
        written = @source.render(dest, sample_rate).clamp(0, space)
        @resample_count = carry + written
        @source_eof = true if written == 0 && @source.finished?
      end

      private def write_resampled_frame(output : Slice(Float32), offset : Int32,
                                        gain : Float32, pan : Float32) : Nil
        idx0 = @resample_cursor.to_i
        idx1 = idx0 + 1 < @resample_count ? idx0 + 1 : idx0
        frac = (@resample_cursor - idx0).to_f32
        left_gain = gain * (1_f32 - {pan, 0_f32}.max)
        right_gain = gain * (1_f32 + {pan, 0_f32}.min)
        l0 = @resample_buf[idx0 * 2]
        r0 = @resample_buf[idx0 * 2 + 1]
        out_idx = offset * 2
        output[out_idx] += (l0 + (@resample_buf[idx1 * 2] - l0) * frac) * left_gain
        output[out_idx + 1] += (r0 + (@resample_buf[idx1 * 2 + 1] - r0) * frac) * right_gain
      end

      private def accumulate_slice(output : Slice(Float32), slice : Slice(Float32), offset : Int32,
                                   written : Int32, sample_clock : UInt64,
                                   clocks : Hash(ClockId, Clock),
                                   modulators : Hash(ModulatorId, Modulator)) : Nil
        automated = @gain_param.automated? || @pan_param.automated?
        const_gain = @gain_param.value.to_f32
        const_pan = @pan_param.value.to_f32
        const_left = const_gain * (1_f32 - {const_pan, 0_f32}.max)
        const_right = const_gain * (1_f32 + {const_pan, 0_f32}.min)
        written.times do |index|
          frame_idx = offset + index
          if automated
            frame_clock = sample_clock + frame_idx.to_u64
            gain = @gain_param.sample(frame_idx, frame_clock, clocks, modulators).to_f32
            pan = @pan_param.sample(frame_idx, frame_clock, clocks, modulators).to_f32
            left = gain * (1_f32 - {pan, 0_f32}.max)
            right = gain * (1_f32 + {pan, 0_f32}.min)
          else
            left = const_left
            right = const_right
          end
          src_idx = index * 2
          dst_idx = frame_idx * 2
          output[dst_idx] += slice[src_idx] * left
          output[dst_idx + 1] += slice[src_idx + 1] * right
        end
      end

      private def ensure_scratch(size : Int32) : Slice(Float32)
        if @scratch.size < size
          @scratch = Slice(Float32).new(size, 0_f32)
        end
        slice = @scratch[0, size]
        slice.fill(0_f32)
        slice
      end
    end

    alias VoiceState = Playback | Streaming | SourcePlayback

    @@next_id = Atomic(UInt64).new(1)
    @id : UInt64 = @@next_id.add(1_u64)
    @next_voice = 0_u64
    @next_clock = 0_u32
    @next_modulator = 0_u32
    @owner = Thread.current
    @buses = [Group.new(-1, 1_f32)]
    @bus_order = [0]
    @solo_active = false
    @voices = {} of Voice => VoiceState
    @clocks = {} of ClockId => Clock
    @modulators = {} of ModulatorId => Modulator
    @events = [] of Completion
    @spare_events = [] of Completion
    @finished = [] of Completion
    @patterns = [] of BankPlayback
    getter sample_rate : Int32
    getter sample_clock = 0_u64

    DEFAULT_MAX_VOICES = 128

    def initialize(@sample_rate = SAMPLE_RATE, @max_voices : Int32 = DEFAULT_MAX_VOICES, *, max_real_clips : Int32? = nil)
      Audio.check_rate(sample_rate)
      raise ArgumentError.new("Audio mixer requires a positive voice limit") unless @max_voices > 0
      self.max_real_clips = max_real_clips if max_real_clips
    end

    def master : Bus
      Bus.new(@id, 0)
    end

    def bus(parent : Bus = master, gain : Number = 1_f32, *, clip_priority : Int32 = 0) : Bus
      gain = gain.to_f32
      check_owner
      check_bus(parent)
      check_gain(gain)
      @buses << Group.new(parent.index, gain, clip_priority)
      rebuild_bus_order
      Bus.new(@id, @buses.size - 1)
    end

    # Monitor paths through any selected bus. A solo on an aux return
    # suppresses the dry route and unrelated voices on downstream buses.
    # An empty array restores the full mix without changing automation.
    def solo(buses : Array(Bus)) : Nil
      check_owner
      buses.each { |bus| check_bus(bus) }
      @solo_active = !buses.empty?
      @buses.each { |group| group.soloed = false }
      buses.each { |bus| @buses[bus.index].soloed = true }
      rebuild_solo
    end

    def solo_path(bus : Bus) : Symbol
      check_owner
      check_bus(bus)
      return :open unless @solo_active
      group = @buses[bus.index]
      return :solo if group.soloed?
      return :through if group.solo_input? && group.solo_output?
      return :source if group.solo_input?
      group.solo_output? ? :return : :excluded
    end

    # Propagate independently in both directions in topological order.
    # Treating all connected buses alike would reopen parallel dry paths.
    private def rebuild_solo
      @buses.each do |group|
        group.solo_input = group.solo_output = !@solo_active || group.soloed?
      end
      return unless @solo_active
      @bus_order.reverse_each do |index|
        group = @buses[index]
        group.each_audio_target { |target| group.solo_input = true if @buses[target].solo_input? }
      end
      @bus_order.each do |index|
        group = @buses[index]
        next unless group.solo_output?
        group.each_audio_target { |target| @buses[target].solo_output = true }
      end
    end

    # --- Musical / Beat Clocks ---

    def add_clock(speed : ClockSpeed, *, ticking : Bool = true) : ClockHandle
      check_owner
      @next_clock += 1_u32
      clock_id = @next_clock
      @clocks[clock_id] = Clock.new(clock_id, speed, ticking: ticking)
      ClockHandle.new(@id, clock_id)
    end

    def clock_time(clock : ClockHandle) : ClockTime
      check_owner
      lookup_clock(clock).time
    end

    def clock_ticking?(clock : ClockHandle) : Bool
      check_owner
      lookup_clock(clock).ticking?
    end

    def clock_start(clock : ClockHandle) : Nil
      check_owner
      lookup_clock(clock).start
    end

    def clock_pause(clock : ClockHandle) : Nil
      check_owner
      lookup_clock(clock).pause
    end

    def clock_stop(clock : ClockHandle) : Nil
      check_owner
      lookup_clock(clock).stop
    end

    def clock_set_speed(clock : ClockHandle, speed : ClockSpeed, tween : Tween = Tween.instant) : Nil
      check_owner
      validate_tween(tween)
      lookup_clock(clock).set_speed(speed, tween, @sample_clock, @sample_rate)
    end

    # --- Modulators ---

    def add_lfo(waveform : LfoWaveform = LfoWaveform::Sine, frequency : Float64 = 1.0,
                amplitude : Float64 = 1.0, offset : Float64 = 0.0, phase : Float64 = 0.0,
                *, clock : ClockHandle? = nil, cycles_per_tick : Float64 = 1.0) : ModulatorHandle
      check_owner
      clock_id = if handle = clock
                   lookup_clock(handle).id
                 end
      mod = LfoModulator.new(
        waveform: waveform,
        frequency: frequency,
        amplitude: amplitude,
        offset: offset,
        starting_phase: phase,
        clock_id: clock_id,
        cycles_per_tick: cycles_per_tick,
      )
      register_modulator(mod)
    end

    def add_lfo(builder : LfoBuilder) : ModulatorHandle
      check_owner
      if cid = builder.clock_id
        raise Error.new("Audio clock does not belong to this mixer") unless @clocks.has_key?(cid)
      end
      register_modulator(builder.build)
    end

    def add_tweener(initial_value : Float64 = 0.0) : ModulatorHandle
      check_owner
      register_modulator(TweenerModulator.new(initial_value))
    end

    def modulator_value(mod : ModulatorHandle) : Float64
      check_owner
      lookup_modulator(mod).value
    end

    def set_modulator_value(mod : ModulatorHandle, value : Float64, tween : Tween = Tween.instant) : Nil
      check_owner
      validate_tween(tween)
      instance = lookup_modulator(mod)
      unless instance.is_a?(TweenerModulator)
        raise ArgumentError.new("Only TweenerModulator supports set_modulator_value")
      end
      instance.set(value, tween, @sample_clock, @sample_rate)
    end

    def bind_voice_gain(voice : Voice, mod : ModulatorHandle,
                        mapping : ModulatorMapping = ModulatorMapping.new) : Nil
      check_owner
      lookup_modulator(mod)
      playback(voice).gain_param.bind(mod.id, mapping)
    end

    def bind_voice_pitch(voice : Voice, mod : ModulatorHandle,
                         mapping : ModulatorMapping = ModulatorMapping.new) : Nil
      check_owner
      lookup_modulator(mod)
      state = playback(voice)
      state.pitch_param.bind(mod.id, mapping)
    end

    def bind_voice_pan(voice : Voice, mod : ModulatorHandle,
                       mapping : ModulatorMapping = ModulatorMapping.new) : Nil
      check_owner
      lookup_modulator(mod)
      playback(voice).pan_param.bind(mod.id, mapping)
    end

    def bind_bus_gain(bus : Bus, mod : ModulatorHandle,
                      mapping : ModulatorMapping = ModulatorMapping.new) : Nil
      check_owner
      check_bus(bus)
      lookup_modulator(mod)
      @buses[bus.index].gain_param.bind(mod.id, mapping)
    end

    # Applies gain reduction to *bus* after inserts and before sends.
    # The source contributes control information only, never extra audio.
    def set_duck(bus : Bus, source : Bus, config : DuckConfig) : Nil
      check_owner
      check_bus(bus)
      check_bus(source)
      raise ArgumentError.new("Sidechain creates a bus routing cycle") if creates_cycle?(source.index, bus.index)
      detach_detector(bus)
      @buses[source.index].detectors << bus.index
      @buses[bus.index].duck = Ducker.new(source.index, config, @sample_rate)
      rebuild_bus_order
    end

    def clear_duck(bus : Bus) : Nil
      check_owner
      check_bus(bus)
      detach_detector(bus)
      rebuild_bus_order
    end

    private def detach_detector(bus)
      group = @buses[bus.index]
      group.duck.try { |duck| @buses[duck.source].detectors.delete(bus.index) }
      group.duck = nil
    end

    def duck_gain(bus : Bus) : Float32
      check_owner
      check_bus(bus)
      @buses[bus.index].duck.try(&.gain.to_f32) || 1_f32
    end

    # --- Aux Send Routing ---

    def add_send(from_bus : Bus, to_bus : Bus, gain : Number = 1.0_f32, *, pre_fader : Bool = false) : Nil
      gain_f = gain.to_f32
      check_owner
      check_bus(from_bus)
      check_bus(to_bus)
      check_gain(gain_f)
      group = @buses[from_bus.index]
      if existing = group.find_send(to_bus.index)
        existing.gain_param.set(gain_f.to_f64)
        existing.pre_fader = pre_fader
        return
      end
      if creates_cycle?(from_bus.index, to_bus.index)
        raise ArgumentError.new("Adding send creates a bus routing cycle")
      end
      group.sends << SendRoute.new(to_bus.index, gain_f, pre_fader)
      rebuild_bus_order
    end

    def set_send_gain(from_bus : Bus, to_bus : Bus, gain : Number, tween : Tween = Tween.instant) : Nil
      gain_f = gain.to_f32
      check_owner
      check_bus(from_bus)
      check_bus(to_bus)
      check_gain(gain_f)
      validate_tween(tween)
      route = @buses[from_bus.index].find_send(to_bus.index)
      raise ArgumentError.new("No send exists between the specified buses") unless route
      route.gain_param.tween_to(gain_f.to_f64, tween, @sample_clock, @sample_rate)
    end

    def remove_send(from_bus : Bus, to_bus : Bus) : Nil
      check_owner
      check_bus(from_bus)
      check_bus(to_bus)
      @buses[from_bus.index].sends.reject! { |route| route.target == to_bus.index }
      rebuild_bus_order
    end

    def sends(bus : Bus) : Array(SendTrack)
      check_owner
      check_bus(bus)
      @buses[bus.index].sends.map do |route|
        SendTrack.new(bus, Bus.new(@id, route.target), route.gain, route.pre_fader?)
      end
    end

    # --- Playback ---

    def play(sound : Sound, bus : Bus = master, gain : Number = 1_f32, pitch : Number = 1_f32,
             pan : Number = 0_f32, at : UInt64 = sample_clock,
             loop_frames : Tuple(Int32, Int32)? = nil,
             start_time : StartTime = StartTime.immediate, *, notify : Bool = true, priority : Int32? = nil) : Voice
      gain_f, pitch_f, pan_f = gain.to_f32, pitch.to_f32, pan.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain_f)
      check_pitch(pitch_f)
      check_pan(pan_f)
      start_frame, pending_clock = resolve_start_time(at, start_time)
      if loop_frames && !(0 <= loop_frames[0] < loop_frames[1] <= sound.frames)
        raise ArgumentError.new("Loop points must enclose a nonempty range within the sound")
      end
      voice = reserve_voice
      @voices[voice] = Playback.new(sound, bus.index, start_frame, gain_f, pitch_f, pan_f, loop_frames, pending_clock, notify, priority)
      voice
    end

    # Decoding occurs on the mixer owner as it fills the output ring.
    def play_stream(path : Path | String, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096, region : StreamRegion? = nil,
                    start_time : StartTime = StartTime.immediate, pitch : Number = 1_f32) : Voice
      start_stream(bus, gain, pan, pitch, at, start_time) do |gain_f, pan_f, start_frame, pending_clock|
        Streaming.new(path.to_s, sample_rate, bus.index, start_frame, gain_f, pan_f,
          loop, buffer_frames, pending_clock, region)
      end
    end

    # :nodoc:
    # A pending music pickup owns one slot. Prepare its replacement before
    # releasing it so a decoder error leaves the original schedule intact.
    def replace_music_stream(prior : Voice, path : String, bus : Bus, at : UInt64) : Voice
      playback(prior)
      check_bus(bus)
      start_frame, pending_clock = resolve_start_time(at, StartTime.immediate)
      stream = Streaming.new(path, sample_rate, bus.index, start_frame, 1_f32, 0_f32,
        false, 4096, pending_clock)
      stop(prior, notify: false)
      voice = reserve_voice
      @voices[voice] = stream
      voice
    end

    # Streams encoded audio (WAV, FLAC, or MP3) directly from any Crystal `IO` via `Kino::Audio::Decoder`.
    def play_stream(io : IO, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096, region : StreamRegion? = nil,
                    start_time : StartTime = StartTime.immediate, pitch : Number = 1_f32) : Voice
      start_stream(bus, gain, pan, pitch, at, start_time) do |gain_f, pan_f, start_frame, pending_clock|
        Streaming.new(io, sample_rate, bus.index, start_frame, gain_f, pan_f,
          loop, buffer_frames, owns_io: false, pending_clock: pending_clock, region: region)
      end
    end

    # Streams encoded audio from *source*, like the path overload.
    def play_stream(source : Content::Source, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096, region : StreamRegion? = nil,
                    start_time : StartTime = StartTime.immediate, pitch : Number = 1_f32) : Voice
      start_stream(bus, gain, pan, pitch, at, start_time) do |gain_f, pan_f, start_frame, pending_clock|
        if source.is_a?(Content::FileSource)
          source.open { }
          Streaming.new(source.path, sample_rate, bus.index, start_frame, gain_f, pan_f,
            loop, buffer_frames, pending_clock, region)
        else
          Streaming.new(source.open(&.getb_to_end), sample_rate, bus.index, start_frame, gain_f, pan_f,
            loop, buffer_frames, pending_clock, region)
        end
      end
    end

    private def start_stream(bus, gain, pan, pitch, at, start_time, &)
      gain_f, pan_f, pitch_f = gain.to_f32, pan.to_f32, pitch.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain_f)
      check_pan(pan_f)
      check_pitch(pitch_f)
      start_frame, pending_clock = resolve_start_time(at, start_time)
      voice = reserve_voice
      stream = yield gain_f, pan_f, start_frame, pending_clock
      stream.pitch_param.set(pitch_f.to_f64)
      @voices[voice] = stream
      voice
    end

    # Plays a custom real-time `SoundSource` through *bus*.
    def play_source(source : SoundSource, *, bus : Bus? = nil, gain : Number = 1.0_f32,
                    pan : Number = 0.0_f32, pitch : Number = 1.0_f32,
                    start_time : StartTime = StartTime.immediate) : Voice
      resolved_bus = bus || master
      gain_f, pan_f, pitch_f = gain.to_f32, pan.to_f32, pitch.to_f32
      check_owner
      check_bus(resolved_bus)
      check_gain(gain_f)
      check_pan(pan_f)
      check_pitch(pitch_f)
      start_frame, pending_clock = resolve_start_time(@sample_clock, start_time)
      voice = reserve_voice
      @voices[voice] = SourcePlayback.new(source, resolved_bus.index, start_frame, gain_f, pitch_f, pan_f, pending_clock)
      voice
    end

    def close : Nil
      check_owner
      until @patterns.empty?
        @patterns.pop.stop(tails: true)
      end
      @voices.each_value { |state| close_voice_state(state) }
      @voices.clear
      @buses.each(&.taps.clear)
      @events.clear
    end

    def voice_count : Int32
      check_owner
      @voices.size
    end

    def voice_available? : Bool
      voice_count + @events.size < @max_voices
    end

    def active?(voice : Voice) : Bool
      check_owner
      @voices.has_key?(voice)
    end

    # Stops immediately. Owners managing private voices may suppress their completion.
    def stop(voice : Voice, *, notify : Bool = true) : Nil
      state = playback(voice)
      @voices.delete(voice)
      close_voice_state(state)
      @events << Completion.new(voice, :stopped, sample_clock) if notify
    end

    def seek(voice : Voice, frame : Int) : Nil
      state = playback(voice)
      return state.seek(frame) if state.is_a?(Streaming)
      return state.seek(frame.to_i) if state.is_a?(SourcePlayback)
      unless 0 <= frame < state.limit
        raise ArgumentError.new("Seek frame is outside the playback range")
      end
      state.phase = frame.to_f64 * @sample_rate
    end

    def gain(bus : Bus, gain : Number) : Nil
      gain_f = gain.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain_f)
      @buses[bus.index].gain_param.set(gain_f.to_f64)
    end

    def gain(bus : Bus) : Float32
      check_owner
      check_bus(bus)
      @buses[bus.index].gain
    end

    def set_bus_gain(bus : Bus, target : Number, tween : Tween = Tween.instant) : Nil
      target_f = target.to_f32
      check_owner
      check_bus(bus)
      check_gain(target_f)
      validate_tween(tween)
      @buses[bus.index].gain_param.tween_to(target_f.to_f64, tween, @sample_clock, @sample_rate)
    end

    # Smoothly ramps *bus*'s gain to *target* over *duration* starting at *start_frame*.
    def ramp_bus_gain(bus : Bus, target : Number, duration : Time::Span, *,
                      start_frame : UInt64 = @sample_clock, equal_power : Bool = false) : Nil
      target_f = target.to_f32
      check_owner
      check_bus(bus)
      check_gain(target_f)
      raise ArgumentError.new("Ramp duration cannot be negative") if duration < Time::Span.zero
      frames = (duration.total_seconds * @sample_rate).round.to_u64
      @buses[bus.index].gain_param.ramp_frames(target_f.to_f64, start_frame, frames, @sample_clock, equal_power: equal_power)
    end

    # Apply a snapshot without rebuilding the rack or interrupting playing voices.
    def apply_snapshot(snapshot : MixerSnapshot, buses : Hash(String, Bus),
                       transition : Time::Span = 250.milliseconds) : Nil
      apply_snapshot(snapshot, buses, Tween.linear(transition))
    end

    def apply_snapshot(snapshot : MixerSnapshot, buses : Hash(String, Bus), tween : Tween) : Nil
      check_owner
      snapshot.bus_gains.each do |name, target|
        if bus = buses[name]?
          set_bus_gain(bus, target, snapshot.tween_for(name, tween))
        end
      end
      apply_controls(snapshot, buses, tween)
    end

    # :nodoc:
    def apply_controls(snapshot : MixerSnapshot, buses : Hash(String, Bus), tween : Tween) : Nil
      check_owner
      snapshot.sends.each do |key, gain|
        set_send_gain(buses[key.bus], buses[key.target], gain, snapshot.tween_for(key, tween))
      end
      snapshot.inserts.each do |key, value|
        EffectConfig.check_control(key, value)
        rack = effects(buses[key.bus])
        raise ArgumentError.new("Invalid insert index") unless 0 <= key.index < rack.size
        rack[key.index].automate(key, value, snapshot.tween_for(key, tween), @sample_clock, @sample_rate)
      end
    end

    # Adds a stereo DSP *effect* insert to *bus*.
    def add_effect(bus : Bus, effect : Effect) : Effect
      check_owner
      check_bus(bus)
      @buses[bus.index].effects << effect
      effect
    end

    # Removes all DSP effects from *bus*.
    def clear_effects(bus : Bus) : Nil
      check_owner
      check_bus(bus)
      @buses[bus.index].effects.clear
    end

    # The DSP effects currently inserted on *bus*.
    def effects(bus : Bus) : Array(Effect)
      check_owner
      check_bus(bus)
      @buses[bus.index].effects
    end

    # Observe read-only interleaved stereo samples and their first frame on
    # the mixer clock. Both positions follow inserts and ducking. Post-fader
    # is before routing to the parent and before master output clipping.
    # The slice is valid only during this callback. A render can deliver
    # several segments. Do not block, raise or modify the mixer here.
    def tap_bus(bus : Bus, *, pre_fader : Bool = false, &listener : Slice(Float32), UInt64 ->) : BusTap
      check_owner
      check_bus(bus)
      tap = BusTap.new(bus, pre_fader, listener)
      @buses[bus.index].taps << tap
      tap
    end

    def remove_tap(tap : BusTap) : Nil
      check_owner
      check_bus(tap.bus)
      @buses[tap.bus.index].taps.delete(tap)
    end

    # Peak and RMS meter levels captured on *bus* during the latest `#render`.
    def meter(bus : Bus) : BusMeter
      check_owner
      check_bus(bus)
      @buses[bus.index].meter
    end

    # Current voice gain before the bus fader and processing.
    def gain(voice : Voice) : Float32
      playback(voice).gain_param.value.to_f32
    end

    def gain(voice : Voice, gain : Number) : Nil
      gain_f = gain.to_f32
      check_gain(gain_f)
      playback(voice).gain_param.set(gain_f.to_f64)
    end

    def set_gain(voice : Voice, target : Number, tween : Tween = Tween.instant) : Nil
      target_f = target.to_f32
      check_owner
      check_gain(target_f)
      validate_tween(tween)
      playback(voice).gain_param.tween_to(target_f.to_f64, tween, @sample_clock, @sample_rate)
    end

    # Schedules a sample-accurate gain ramp on *voice* (optionally equal-power
    # for phase-locked adaptive music stem crossfades).
    def ramp_voice_gain(voice : Voice, target : Number, *,
                        start_frame : UInt64 = @sample_clock,
                        duration_frames : UInt64 = 0_u64,
                        equal_power : Bool = false) : Nil
      target_f = target.to_f32
      check_owner
      check_gain(target_f)
      playback(voice).gain_param.ramp_frames(target_f.to_f64, start_frame, duration_frames, @sample_clock, equal_power: equal_power)
    end

    def pitch(voice : Voice, pitch : Number) : Nil
      pitch_f = pitch.to_f32
      check_pitch(pitch_f)
      state = playback(voice)
      state.pitch_param.set(pitch_f.to_f64)
    end

    def set_pitch(voice : Voice, target : Number, tween : Tween = Tween.instant) : Nil
      target_f = target.to_f32
      check_owner
      check_pitch(target_f)
      validate_tween(tween)
      state = playback(voice)
      state.pitch_param.tween_to(target_f.to_f64, tween, @sample_clock, @sample_rate)
    end

    def pan(voice : Voice, pan : Number) : Nil
      pan_f = pan.to_f32
      check_pan(pan_f)
      playback(voice).pan_param.set(pan_f.to_f64)
    end

    def set_pan(voice : Voice, target : Number, tween : Tween = Tween.instant) : Nil
      target_f = target.to_f32
      check_owner
      check_pan(target_f)
      validate_tween(tween)
      playback(voice).pan_param.tween_to(target_f.to_f64, tween, @sample_clock, @sample_rate)
    end

    # Sets per-voice occlusion (`0.0` unobstructed .. `1.0` fully muffled via
    # low-pass filtering and attenuation).
    def occlusion(voice : Voice, amount : Number) : Nil
      occ = amount.to_f32
      check_occlusion(occ)
      state = playback(voice)
      state.occlusion_param.set(occ.to_f64) if state.is_a?(Occlusion)
    end

    # Tweens per-voice occlusion (`0.0..1.0`) over *tween*.
    def set_occlusion(voice : Voice, target : Number, tween : Tween = Tween.instant) : Nil
      occ = target.to_f32
      check_owner
      check_occlusion(occ)
      validate_tween(tween)
      state = playback(voice)
      state.occlusion_param.tween_to(occ.to_f64, tween, @sample_clock, @sample_rate) if state.is_a?(Occlusion)
    end

    # Returns and clears the pending completion events.
    def drain_events : Array(Completion)
      check_owner
      events, @events = @events, [] of Completion
      events
    end

    # Yields and clears the pending completion events, oldest first, without
    # allocating. Events raised while yielding are kept for the next drain.
    def drain_events(& : Completion ->) : Nil
      check_owner
      return if @events.empty?
      events, @events = @events, @spare_events
      begin
        events.each { |event| yield event }
      ensure
        events.clear
        @spare_events = events
      end
    end

    # :nodoc:
    def own_pattern_stream(voice : Voice, run : BankPlayback) : Nil
      state = playback(voice)
      state.pattern = run if state.is_a?(Streaming)
    end

    # :nodoc:
    def schedule_pattern(run : BankPlayback, bus : Bus) : Nil
      check_owner
      check_bus(bus)
      raise Error.new("Too many concurrent bank patterns") if @patterns.size >= @max_voices
      run.tick if run.next_frame == @sample_clock
      enqueue_pattern(run) if run.repeating?
    end

    # :nodoc:
    def cancel_pattern(run : BankPlayback) : Nil
      check_owner
      @patterns.delete(run)
    end

    # Update the queue only when the deadline moved. During an observer
    # callback the run is already dequeued and render will reinsert it.
    # :nodoc:
    def retime_pattern(run : BankPlayback, &) : Nil
      check_owner
      before = run.next_frame
      yield
      enqueue_pattern(run) if before != run.next_frame && @patterns.delete(run)
    end

    # Keep equal deadlines in registration order for deterministic limits.
    private def enqueue_pattern(run)
      index = @patterns.index { |other| other.next_frame > run.next_frame } || @patterns.size
      @patterns.insert(index, run)
    end

    {% if flag?(:garnet_profile) %}
      # Value-only gauges and cumulative work. The plugin samples these on
      # the owner thread, then differences totals once per world frame.
      record ProfileSnapshot, voices : Int32 = 0, scheduled : Int32 = 0,
        streams : Int32 = 0, sources : Int32 = 0, clip_bytes : Int64 = 0_i64,
        stream_buffer_bytes : Int64 = 0_i64, render_time : Time::Span = Time::Span.zero,
        read_time : Time::Span = Time::Span.zero, read_frames : Int64 = 0_i64, virtual_clips : Int32 = 0

      @render_time = Time::Span.zero
      @stream_read_time = Time::Span.zero
      @stream_read_frames = 0_i64
      @profile_clips = Set(UInt64).new

      def profile_snapshot : ProfileSnapshot
        check_owner
        scheduled = streams = sources = virtual_clips = 0
        clip_bytes = buffer_bytes = 0_i64
        @profile_clips.clear
        @voices.each_value do |state|
          scheduled += 1 if state.pending_clock || state.start > @sample_clock
          case state
          in Playback
            virtual_clips += 1 if state.virtual?
            if @profile_clips.add?(state.sound.object_id)
              clip_bytes += state.sound.frames.to_i64 * 2 * sizeof(Float32)
            end
          in Streaming
            streams += 1
            buffer_bytes += state.buffer_bytes
          in SourcePlayback
            sources += 1
          end
        end
        ProfileSnapshot.new(@voices.size, scheduled, streams, sources, clip_bytes,
          buffer_bytes, @render_time, @stream_read_time, @stream_read_frames, virtual_clips)
      end
    {% end %}

    # Fill a caller-owned interleaved stereo block and advance the sample clock.
    def render(output : Slice(Float32)) : Nil
      check_owner
      raise ArgumentError.new("Stereo buffer requires an even number of samples") unless output.size.even?
      {% if flag?(:garnet_profile) %}
        started = Time.instant
      {% end %}
      rendered = 0
      while run = @patterns.first?
        frames = run.next_frame - @sample_clock
        break if frames >= output.size // 2
        count = frames.to_i
        if count > 0
          render_segment(output[0, count * 2], rendered)
          output = output[count * 2..]
          rendered += count
          # A failed decoder may have cancelled the next trigger.
          next unless @patterns.first? == run
        end
        @patterns.shift
        run.tick
        enqueue_pattern(run) if run.repeating?
      end
      render_segment(output, rendered)
      {% if flag?(:garnet_profile) %}
        @render_time += Time.instant - started
      {% end %}
    end

    private def render_segment(output, rendered)
      frames = output.size // 2
      finish = @sample_clock + frames.to_u64
      output.fill(0_f32)

      step_clocks_and_modulators(frames, finish)
      bus_slices = @buses.map(&.ensure_buffer(output.size))
      render_voices(bus_slices, frames, finish)
      # At this point buffers hold local voices only. Streams and sources
      # have advanced, but only inputs that can reach a solo may enter DSP.
      if @solo_active
        @buses.each_with_index { |group, i| bus_slices[i].fill(0_f32) unless group.solo_input? }
      end
      process_buses(bus_slices, output, frames, finish, rendered)
      finalize_finished_voices
      output.map! { |sample| sample.clamp(-1_f32, 1_f32) }
      @sample_clock = finish
    end

    private def step_clocks_and_modulators(frames : Int32, finish : UInt64) : Nil
      return if frames == 0 || (@clocks.empty? && @modulators.empty?)
      @clocks.each_value(&.prepare_trace(frames))
      @modulators.each_value(&.prepare_trace(frames))

      frames.times do |frame_idx|
        frame_clock = @sample_clock + frame_idx.to_u64
        @clocks.each_value(&.record_trace(frame_idx))
        @modulators.each_value do |mod|
          mod.step_frame(frame_idx, frame_clock, @sample_rate, @clocks, @modulators)
        end
        @clocks.each_value do |clock|
          clock.advance_one(frame_idx, frame_clock, @sample_rate, @clocks, @modulators)
        end
      end

      @clocks.each_value(&.settle(finish, @modulators))
      @modulators.each_value(&.finish_block(finish, @sample_rate, @clocks, @modulators))
    end

    private def render_voices(bus_slices : Array(Slice(Float32)), frames : Int32, finish : UInt64) : Nil
      budget = @clip_budget
      budget.try(&.prepare(frames, @bus_order, @buses))
      @voices.each do |voice, state|
        if offset = resolve_voice_offset(state, frames, finish)
          advance_voice_params_silent(state, offset) if offset > 0
          if budget && state.is_a?(Playback)
            budget.add(voice, state, offset, @buses[state.bus])
          else
            render_voice(voice, state, bus_slices[state.bus], offset, frames, finish)
          end
        else
          advance_voice_params_silent(state, frames)
        end
      end
      budget.try &.each do |voice, clip, offset|
        render_voice(voice, clip, bus_slices[clip.bus], offset, frames, finish)
      end
    end

    private def render_voice(voice, state, buffer, offset, frames, finish)
      release = state.release.try(&.finish) unless state.is_a?(SourcePlayback)
      if release && release <= finish
        frames = (release - @sample_clock).to_i
      end
      if ended = mix(state, buffer, offset, frames)
        error = voice_error(state)
        kind = error ? CompletionKind::Failed : CompletionKind::Finished
        @finished << Completion.new(voice, kind, @sample_clock + ended.to_u64, error)
      elsif release && release <= finish
        @finished << Completion.new(voice, :stopped, release)
      else
        settle_voice_params(state, finish)
      end
    end

    private def process_buses(bus_slices : Array(Slice(Float32)), output : Slice(Float32),
                              frames : Int32, finish : UInt64, rendered : Int32) : Nil
      @bus_order.each do |bus_idx|
        group = @buses[bus_idx]
        buf = bus_slices[bus_idx]
        group.effects.each { |effect| effect.process_mix(buf, @sample_rate, @sample_clock, @clocks, @modulators, rendered) }
        group.duck.try { |duck| duck.process(buf, bus_slices[duck.source]) }
        # A disconnected effect tail must not trigger a sidechain.
        buf.fill(0_f32) unless group.solo_input? || group.solo_output?
        group.notify_taps(buf, @sample_clock, pre_fader: true)
        apply_sends(group, buf, bus_slices, frames, finish, pre_fader: true)
        apply_bus_gain(group, buf, frames, finish)
        group.notify_taps(buf, @sample_clock, pre_fader: false)
        apply_sends(group, buf, bus_slices, frames, finish, pre_fader: false)
        group.meter = measure_meter(buf, frames, group.meter, rendered)
        if bus_idx == 0
          output.copy_from(buf)
        elsif group.routes_to?(@buses[group.parent])
          parent_buf = bus_slices[group.parent]
          buf.size.times { |idx| parent_buf[idx] += buf[idx] }
        end
      end
    end

    private def finalize_finished_voices : Nil
      @finished.sort_by!(&.sample_frame)
      @finished.each do |event|
        if state = @voices.delete(event.voice)
          close_voice_state(state)
          next if state.is_a?(Playback) && !state.notify?
          if state.is_a?(Streaming) && (run = state.pattern)
            event.error.try { |message| run.stream_failed(message) }
            next
          end
        end
        @events << event
      end
      @finished.clear
    end

    private def apply_sends(group : Group, buf : Slice(Float32), bus_slices : Array(Slice(Float32)),
                            frames : Int32, finish : UInt64, *, pre_fader : Bool) : Nil
      group.sends.each do |route|
        next unless route.pre_fader? == pre_fader
        param = route.gain_param
        unless group.routes_to?(@buses[route.target])
          param.advance_silent(frames, @sample_clock, @clocks, @modulators)
          next
        end
        dest = bus_slices[route.target]
        if param.automated?
          frames.times do |frame_idx|
            send_gain = param.sample(frame_idx, @sample_clock + frame_idx.to_u64, @clocks, @modulators).to_f32
            idx = frame_idx * 2
            dest[idx] += buf[idx] * send_gain
            dest[idx + 1] += buf[idx + 1] * send_gain
          end
          param.settle(finish, @modulators)
        else
          send_gain = route.gain
          next if send_gain == 0_f32
          buf.size.times { |idx| dest[idx] += buf[idx] * send_gain }
        end
      end
    end

    private def apply_bus_gain(group : Group, buf : Slice(Float32), frames : Int32, finish : UInt64) : Nil
      param = group.gain_param
      if param.automated?
        frames.times do |frame_idx|
          gain = param.sample(frame_idx, @sample_clock + frame_idx.to_u64, @clocks, @modulators).to_f32
          idx = frame_idx * 2
          buf[idx] *= gain
          buf[idx + 1] *= gain
        end
        param.settle(finish, @modulators)
      elsif group.gain != 1_f32
        gain = group.gain
        buf.size.times { |idx| buf[idx] *= gain }
      end
    end

    private def measure_meter(buf : Slice(Float32), frames : Int32, previous : BusMeter, rendered : Int32) : BusMeter
      return BusMeter.new if frames == 0
      peak_l = 0_f32
      peak_r = 0_f32
      sum_l = 0.0
      sum_r = 0.0
      # Meters cover the caller's complete block, including earlier segments.
      if rendered > 0
        peak_l = previous.peak_left
        peak_r = previous.peak_right
        sum_l = previous.rms_left.to_f64 ** 2 * rendered
        sum_r = previous.rms_right.to_f64 ** 2 * rendered
      end
      frames.times do |frame|
        left = buf[frame * 2]
        right = buf[frame * 2 + 1]
        al = left.abs.to_f32
        ar = right.abs.to_f32
        peak_l = al if al > peak_l
        peak_r = ar if ar > peak_r
        sum_l += left.to_f64 * left.to_f64
        sum_r += right.to_f64 * right.to_f64
      end
      frames += rendered
      BusMeter.new(peak_l, peak_r, ::Math.sqrt(sum_l / frames).to_f32, ::Math.sqrt(sum_r / frames).to_f32)
    end

    private def mix(state : Playback, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      budget = @clip_budget
      routed = !budget || (@buses[state.bus].solo_input? && @buses[state.bus].clip_weight > 0)
      # Budget coverage is for the full buffer even if this voice ends early.
      return skip_clip(state, offset, frames) if budget && skip_clip?(state, budget, output.size // 2, routed)
      phase = state.phase
      limit = state.limit
      end_phase = limit.to_f64 * @sample_rate
      source_rate = state.sound.sample_rate.to_f64
      loop_frames = state.loop_frames
      while offset < frames
        frame_clock = @sample_clock + offset.to_u64
        current_gain = state.gain_param.sample(offset, frame_clock, @clocks, @modulators).to_f32
        current_gain = BankRelease.apply(current_gain, frame_clock, state.release)
        current_pan = state.pan_param.sample(offset, frame_clock, @clocks, @modulators).to_f32
        current_pitch = state.pitch_param.sample(offset, frame_clock, @clocks, @modulators)
        current_occ = state.occlusion_param.sample(offset, frame_clock, @clocks, @modulators).to_f32
        if budget && !(routed && budget.claim(offset, current_gain))
          state.virtual = true
        else
          state.virtual = false if budget
          left = current_gain * (1_f32 - {current_pan, 0_f32}.max)
          right = current_gain * (1_f32 + {current_pan, 0_f32}.min)
          cursor = phase / @sample_rate
          write_sound_sample(state, cursor, limit, loop_frames, output, offset, left, right, current_occ)
        end
        offset += 1
        phase += current_pitch * source_rate
        if phase >= end_phase
          return offset unless loop_frames
          first, last = loop_frames
          loop_start = first.to_f64 * @sample_rate
          phase = loop_start + (phase - loop_start) % ((last - first).to_f64 * @sample_rate)
        end
      end
      state.phase = phase
      nil
    end

    private def write_sound_sample(state : Playback, cursor : Float64, limit : Int32,
                                   loop_frames : Tuple(Int32, Int32)?, output : Slice(Float32),
                                   offset : Int32, left : Float32, right : Float32,
                                   occlusion : Float32) : Nil
      sound = state.sound
      frame = cursor.to_i
      next_frame = frame + 1
      if next_frame == limit
        next_frame = loop_frames ? loop_frames[0] : frame
      end
      fraction = (cursor - frame).to_f32
      index = offset * 2
      current_left = sound.sample(frame, 0)
      current_right = sound.sample(frame, 1)
      sample_l = current_left + (sound.sample(next_frame, 0) - current_left) * fraction
      sample_r = current_right + (sound.sample(next_frame, 1) - current_right) * fraction
      sample_l, sample_r = state.filter(sample_l, sample_r, occlusion, @sample_rate)
      output[index] += sample_l * left
      output[index + 1] += sample_r * right
    end

    private def mix(state : Streaming, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      {% if flag?(:garnet_profile) %}
        before_time = state.read_time
        before_frames = state.read_frames
      {% end %}
      ended = state.mix(output, offset, frames, @sample_clock, @clocks, @modulators)
      {% if flag?(:garnet_profile) %}
        # Capture reads before completed voices are removed from the mixer.
        @stream_read_time += state.read_time - before_time
        @stream_read_frames += state.read_frames - before_frames
      {% end %}
      ended
    end

    private def mix(state : SourcePlayback, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      state.mix(output, offset, frames, @sample_rate, @sample_clock, @clocks, @modulators)
    end

    private def resolve_voice_offset(state : VoiceState, frames : Int32, finish : UInt64) : Int32?
      if pending = state.pending_clock
        clock = @clocks[pending.clock_id]?
        return unless clock
        frames.times do |frame_idx|
          if clock.trace_at(frame_idx) >= pending.ticks
            state.pending_clock = nil
            state.start = @sample_clock + frame_idx.to_u64
            return frame_idx
          end
        end
        return
      end
      return if state.start >= finish
      state.start > @sample_clock ? (state.start - @sample_clock).to_i : 0
    end

    private def advance_voice_params_silent(state : VoiceState, count : Int32) : Nil
      state.gain_param.advance_silent(count, @sample_clock, @clocks, @modulators)
      state.pan_param.advance_silent(count, @sample_clock, @clocks, @modulators)
      if state.is_a?(Occlusion)
        state.occlusion_param.advance_silent(count, @sample_clock, @clocks, @modulators)
      end
      state.pitch_param.advance_silent(count, @sample_clock, @clocks, @modulators)
    end

    private def settle_voice_params(state : VoiceState, finish : UInt64) : Nil
      state.gain_param.settle(finish, @modulators)
      state.pan_param.settle(finish, @modulators)
      if state.is_a?(Occlusion)
        state.occlusion_param.settle(finish, @modulators)
      end
      state.pitch_param.settle(finish, @modulators)
    end

    private def check_occlusion(amount : Float32) : Nil
      raise ArgumentError.new("Audio occlusion must be within [0, 1]") unless (0_f32..1_f32).includes?(amount)
    end

    private def voice_error(state : VoiceState) : String?
      case state
      when Streaming, SourcePlayback then state.error
      end
    end

    private def close_voice_state(state : VoiceState) : Nil
      case state
      when Streaming, SourcePlayback then state.close
      end
    end

    private def register_modulator(mod : Modulator) : ModulatorHandle
      @next_modulator += 1_u32
      mod_id = @next_modulator
      @modulators[mod_id] = mod
      ModulatorHandle.new(@id, mod_id)
    end

    private def resolve_start_time(at : UInt64, start_time : StartTime) : Tuple(UInt64, ClockTime?)
      case start_time.kind
      in .immediate?
        if at < @sample_clock
          raise ArgumentError.new("A voice start must be at or after the mixer clock")
        end
        {at, nil}
      in .delay?
        delay_frames = (start_time.delay_seconds * @sample_rate).round.to_u64
        {@sample_clock + delay_frames, nil}
      in .clock?
        clock_time = start_time.clock_time || raise ArgumentError.new("StartTime::Clock requires a ClockTime")
        raise Error.new("Audio clock does not belong to this mixer") unless @clocks.has_key?(clock_time.clock_id)
        {@sample_clock, clock_time}
      end
    end

    private def validate_tween(tween : Tween) : Nil
      if tween.start_time.clock?
        clock_time = tween.start_time.clock_time
        unless clock_time && @clocks.has_key?(clock_time.clock_id)
          raise Error.new("Audio clock does not belong to this mixer")
        end
      end
    end

    private def creates_cycle?(from_idx : Int32, to_idx : Int32) : Bool
      return true if from_idx == to_idx
      visited = Array(Bool).new(@buses.size, false)
      stack = [to_idx]
      while curr = stack.pop?
        next if visited[curr]
        visited[curr] = true
        @buses[curr].each_target do |target|
          return true if target == from_idx
          stack << target
        end
      end
      false
    end

    private def rebuild_bus_order : Nil
      count = @buses.size
      indegree = Array(Int32).new(count, 0)
      count.times do |bus_idx|
        @buses[bus_idx].each_target { |target| indegree[target] += 1 }
      end

      queue = [] of Int32
      (count - 1).downto(0) { |bus_idx| queue << bus_idx if indegree[bus_idx] == 0 }
      @bus_order = sort_buses(queue, indegree, count)
      rebuild_solo if @solo_active
    end

    private def sort_buses(queue : Array(Int32), indegree : Array(Int32), count : Int32) : Array(Int32)
      order = Array(Int32).new(count)
      head = 0
      while head < queue.size
        curr = queue[head]
        head += 1
        order << curr
        @buses[curr].each_target do |target|
          indegree[target] -= 1
          queue << target if indegree[target] == 0
        end
      end
      order
    end

    private def reserve_voice : Voice
      if @voices.size + @events.size >= @max_voices
        raise Error.new("Audio voice capacity reached; drain pending completion events")
      end
      @next_voice += 1
      Voice.new(@id, @next_voice)
    end

    private def check_owner
      raise Error.new("Audio mixer belongs to its creating thread") unless Thread.current.same?(@owner)
    end

    private def check_bus(bus : Bus)
      unless bus.mixer_id == @id && 0 <= bus.index < @buses.size
        raise Error.new("Audio bus does not belong to this mixer")
      end
    end

    private def lookup_clock(handle : ClockHandle) : Clock
      if handle.mixer_id == @id
        if clock = @clocks[handle.id]?
          return clock
        end
      end
      raise Error.new("Audio clock does not belong to this mixer")
    end

    private def lookup_modulator(handle : ModulatorHandle) : Modulator
      if handle.mixer_id == @id
        if mod = @modulators[handle.id]?
          return mod
        end
      end
      raise Error.new("Audio modulator does not belong to this mixer")
    end

    private def playback(voice : Voice) : VoiceState
      check_owner
      @voices[voice]? || raise Error.new("Audio voice is no longer active in this mixer")
    end

    private def check_gain(gain : Float32)
      raise ArgumentError.new("Audio gain must be within [0, 1]") unless (0_f32..1_f32).includes?(gain)
    end

    private def check_pitch(pitch : Float32)
      raise ArgumentError.new("Audio pitch must be positive and finite") unless pitch.finite? && pitch > 0
    end

    private def check_pan(pan : Float32)
      raise ArgumentError.new("Audio pan must be within [-1, 1]") unless (-1_f32..1_f32).includes?(pan)
    end
  end
end
