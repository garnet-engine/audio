module Garnet::Audio
  record Bus, mixer_id : UInt64, index : Int32
  record Voice, mixer_id : UInt64, serial : UInt64

  enum CompletionKind
    Finished
    Stopped
    Failed
    # Never started: an `Output#play_at` cue no listener heard, or one that
    # found no free voice or hit its voice limit.
    Skipped
  end
  record Completion, voice : Voice, kind : CompletionKind, sample_frame : UInt64, error : String? = nil

  # Single-owner mixer with an explicit output sample clock.
  class Mixer
    private struct GainRamp
      property start_frame : UInt64
      property duration_frames : UInt64
      property start_gain : Float32
      property target_gain : Float32
      property? equal_power : Bool

      def initialize(@start_frame, @duration_frames, @start_gain, @target_gain, @equal_power = false)
      end

      def value_at(frame : UInt64) : Float32
        return @start_gain if frame <= @start_frame
        if @duration_frames == 0_u64 || frame >= @start_frame + @duration_frames
          return @target_gain
        end
        t = (frame - @start_frame).to_f64 / @duration_frames.to_f64
        if @equal_power
          fade_out = ::Math.cos(t * ::Math::PI * 0.5)
          fade_in = ::Math.sin(t * ::Math::PI * 0.5)
          (@start_gain * fade_out + @target_gain * fade_in).to_f32
        else
          (@start_gain + (@target_gain - @start_gain) * t).to_f32
        end
      end

      def finished?(frame : UInt64) : Bool
        frame >= @start_frame + @duration_frames
      end
    end

    private class Group
      getter parent : Int32
      property gain : Float32
      getter effects = [] of Effect
      property meter : BusMeter = BusMeter.new
      property ramp : GainRamp? = nil
      property buffer : Slice(Float32) = Slice(Float32).empty

      def initialize(@parent, @gain)
      end

      def ensure_buffer(size : Int32) : Slice(Float32)
        if @buffer.size < size
          @buffer = Slice(Float32).new(size, 0_f32)
        end
        slice = @buffer[0, size]
        slice.fill(0_f32)
        slice
      end
    end

    private class Playback
      getter sound : Sound, bus : Int32, start : UInt64
      getter loop_frames : Tuple(Int32, Int32)?
      property gain : Float32, pitch : Float32, pan : Float32
      property cursor = 0_f64
      property ramp : GainRamp? = nil

      def initialize(@sound, @bus, @start, @gain, @pitch, @pan, @loop_frames)
      end

      def limit : Int32
        @loop_frames.try(&.[1]) || @sound.frames
      end
    end

    private class Streaming
      getter bus : Int32, start : UInt64, error : String?
      property gain : Float32, pan : Float32
      property ramp : GainRamp? = nil
      @decoder : Kino::Audio::Decoder? = nil
      @owned_io : IO? = nil
      # The mixer owner: stream decoders are only touched on that thread.
      @owner = Thread.current
      @buffer : Slice(Float32)
      @count = 0
      @cursor = 0

      def initialize(io : IO, rate : Int32, @bus, @start, @gain, @pan, @loop : Bool, buffer_frames : Int32, owns_io : Bool = false)
        raise ArgumentError.new("Invalid streaming buffer size") unless (1..65_536).includes?(buffer_frames)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        @owned_io = owns_io ? io : nil
        begin
          @decoder = Kino::Audio::Decoder.new(io, sample_rate: rate, channels: 2)
        rescue ex : Kino::Audio::Error | IO::Error
          io.close if owns_io
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{ex.message}")
        end
      end

      def initialize(path : String, rate : Int32, @bus, @start, @gain, @pan, @loop : Bool, buffer_frames : Int32)
        unless (1..65_536).includes?(buffer_frames) && !path.includes?('\0')
          raise ArgumentError.new("Invalid streaming path or buffer size")
        end
        @buffer = Slice(Float32).new(buffer_frames * 2)
        file = begin
          File.open(path, "rb")
        rescue ex : IO::Error
          raise Error.new("Could not open audio stream: #{path} (#{ex.message})")
        end
        @owned_io = file
        begin
          @decoder = Kino::Audio::Decoder.new(file, sample_rate: rate, channels: 2)
        rescue ex : Kino::Audio::Error | IO::Error
          file.close
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{path} (#{ex.message})")
        end
      end

      # Decodes from an in-memory copy of *encoded* via `Kino::Audio::Decoder`.
      def initialize(encoded : Bytes, rate : Int32, @bus, @start, @gain, @pan, @loop : Bool, buffer_frames : Int32)
        raise ArgumentError.new("Invalid streaming buffer size") unless (1..65_536).includes?(buffer_frames)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        mem = IO::Memory.new(encoded.dup, writeable: false)
        @owned_io = mem
        begin
          @decoder = Kino::Audio::Decoder.new(mem, sample_rate: rate, channels: 2)
        rescue ex : Kino::Audio::Error | IO::Error
          mem.close
          @owned_io = nil
          raise Error.new("Could not open audio stream: #{ex.message}")
        end
      end

      def seek(frame : Int32) : Nil
        raise ArgumentError.new("Negative audio seek") if frame < 0
        dec = @decoder || raise Error.new("Audio stream is closed")
        dec.seek(frame.to_i64)
        @count = @cursor = 0
      rescue ex : Kino::Audio::Error | IO::Error
        raise Error.new("Could not seek audio stream: #{ex.message}")
      end

      def mix(output : Slice(Float32), first : Int32, frames : Int32, left : Float32, right : Float32) : Int32?
        offset = first
        while offset < frames
          if @cursor == @count
            fill
            if @count == 0
              return offset unless @loop
              seek(0)
              fill
              return offset if @count == 0
            end
          end
          count = {@count - @cursor, frames - offset}.min
          count.times do |index|
            input = (@cursor + index) * 2
            destination = (offset + index) * 2
            output[destination] += @buffer[input] * left
            output[destination + 1] += @buffer[input + 1] * right
          end
          @cursor += count
          offset += count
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

      private def fill : Nil
        dec = @decoder || raise Error.new("Audio stream is closed")
        @count = dec.read(@buffer)
        @cursor = 0
      rescue ex : Kino::Audio::Error | IO::Error
        raise Error.new("Could not read audio stream: #{ex.message}")
      end
    end

    @@next_id = Atomic(UInt64).new(1)
    @id : UInt64 = @@next_id.add(1_u64)
    @next_voice = 0_u64
    @owner = Thread.current
    @buses = [Group.new(0, 1_f32)]
    @effective = [1_f32]
    @voices = {} of Voice => Playback | Streaming
    @events = [] of Completion
    @spare_events = [] of Completion
    @finished = [] of Completion
    getter sample_rate : Int32
    getter sample_clock = 0_u64

    def initialize(@sample_rate = SAMPLE_RATE, @max_voices : Int32 = 128)
      Audio.check_rate(sample_rate)
      raise ArgumentError.new("Audio mixer requires a positive voice limit") unless @max_voices > 0
    end

    def master : Bus
      Bus.new(@id, 0)
    end

    def bus(parent : Bus = master, gain : Number = 1_f32) : Bus
      gain = gain.to_f32
      check_owner
      check_bus(parent)
      check_gain(gain)
      @buses << Group.new(parent.index, gain)
      @effective << 0_f32
      Bus.new(@id, @buses.size - 1)
    end

    def play(sound : Sound, bus : Bus = master, gain : Number = 1_f32, pitch : Number = 1_f32,
             pan : Number = 0_f32, at : UInt64 = sample_clock,
             loop_frames : Tuple(Int32, Int32)? = nil) : Voice
      gain, pitch, pan = gain.to_f32, pitch.to_f32, pan.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain)
      check_pitch(pitch)
      check_pan(pan)
      if at < sample_clock
        raise ArgumentError.new("A voice start must be at or after the mixer clock")
      end
      if loop_frames && !(0 <= loop_frames[0] < loop_frames[1] <= sound.frames)
        raise ArgumentError.new("Loop points must enclose a nonempty range within the sound")
      end
      voice = reserve_voice
      @voices[voice] = Playback.new(sound, bus.index, at, gain, pitch, pan, loop_frames)
      voice
    end

    # Decoding occurs on the mixer owner as it fills the output ring.
    def play_stream(path : Path | String, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096) : Voice
      gain, pan = gain.to_f32, pan.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain)
      check_pan(pan)
      raise ArgumentError.new("A voice start must be at or after the mixer clock") if at < sample_clock
      voice = reserve_voice
      @voices[voice] = Streaming.new(path.to_s, sample_rate, bus.index, at, gain, pan, loop, buffer_frames)
      voice
    end

    # Streams encoded audio from *source*, like the path overload.
    #
    # A `Content::FileSource` is checked against its revision (raising
    # `Content::ChangedSource` if the file changed), then decoded
    # incrementally from its path. Any other source is read into memory once
    # when the voice starts and decoded incrementally from that copy.
    #
    # ```
    # music = Garnet::Content::FileSource.new("theme.flac")
    # mixer.play_stream(music, bus: music_bus, loop: true)
    # ```
    # Streams encoded audio (WAV, FLAC, or MP3) directly from any Crystal `IO` via `Kino::Audio::Decoder`.
    def play_stream(io : IO, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096) : Voice
      gain, pan = gain.to_f32, pan.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain)
      check_pan(pan)
      raise ArgumentError.new("A voice start must be at or after the mixer clock") if at < sample_clock
      voice = reserve_voice
      @voices[voice] = Streaming.new(io, sample_rate, bus.index, at, gain, pan, loop, buffer_frames, owns_io: false)
      voice
    end

    def play_stream(source : Content::Source, bus : Bus = master, gain : Number = 1_f32, pan : Number = 0_f32,
                    at : UInt64 = sample_clock, *, loop = false, buffer_frames = 4096) : Voice
      gain, pan = gain.to_f32, pan.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain)
      check_pan(pan)
      raise ArgumentError.new("A voice start must be at or after the mixer clock") if at < sample_clock
      voice = reserve_voice
      @voices[voice] = if source.is_a?(Content::FileSource)
                         source.open { }
                         Streaming.new(source.path, sample_rate, bus.index, at, gain, pan, loop, buffer_frames)
                       else
                         Streaming.new(source.open(&.getb_to_end), sample_rate, bus.index, at, gain, pan, loop, buffer_frames)
                       end
      voice
    end

    def close : Nil
      check_owner
      @voices.each_value { |state| state.close if state.is_a?(Streaming) }
      @voices.clear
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
      state.close if state.is_a?(Streaming)
      @events << Completion.new(voice, :stopped, sample_clock) if notify
    end

    def seek(voice : Voice, frame : Int32) : Nil
      state = playback(voice)
      return state.seek(frame) if state.is_a?(Streaming)
      unless 0 <= frame < state.limit
        raise ArgumentError.new("Seek frame is outside the playback range")
      end
      state.cursor = frame.to_f64
    end

    def gain(bus : Bus, gain : Number) : Nil
      gain = gain.to_f32
      check_owner
      check_bus(bus)
      check_gain(gain)
      group = @buses[bus.index]
      group.gain = gain
      group.ramp = nil
    end

    def gain(bus : Bus) : Float32
      check_owner
      check_bus(bus)
      @buses[bus.index].gain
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
      group = @buses[bus.index]
      if frames == 0_u64 && start_frame <= @sample_clock
        group.gain = target_f
        group.ramp = nil
      else
        group.ramp = GainRamp.new(start_frame, frames, group.gain, target_f, equal_power)
      end
    end

    # Applies every bus gain in *snapshot* with a smooth transition ramp.
    def apply_snapshot(snapshot : MixerSnapshot, buses : Hash(String, Bus),
                       transition : Time::Span = 250.milliseconds) : Nil
      check_owner
      snapshot.bus_gains.each do |name, target|
        if bus = buses[name]?
          ramp_bus_gain(bus, target, transition)
        end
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

    # Peak and RMS meter levels captured on *bus* during the latest `#render`.
    def meter(bus : Bus) : BusMeter
      check_owner
      check_bus(bus)
      @buses[bus.index].meter
    end

    def gain(voice : Voice, gain : Number) : Nil
      gain = gain.to_f32
      check_gain(gain)
      state = playback(voice)
      state.gain = gain
      state.ramp = nil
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
      state = playback(voice)
      if duration_frames == 0_u64 && start_frame <= @sample_clock
        state.gain = target_f
        state.ramp = nil
      else
        state.ramp = GainRamp.new(start_frame, duration_frames, state.gain, target_f, equal_power)
      end
    end

    def pitch(voice : Voice, pitch : Number) : Nil
      pitch = pitch.to_f32
      check_pitch(pitch)
      state = playback(voice)
      raise ArgumentError.new("Pitch is available for in-memory sounds") if state.is_a?(Streaming)
      state.pitch = pitch
    end

    def pan(voice : Voice, pan : Number) : Nil
      pan = pan.to_f32
      check_pan(pan)
      playback(voice).pan = pan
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

    # Fill a caller-owned interleaved stereo block and advance the sample clock.
    def render(output : Slice(Float32)) : Nil
      check_owner
      raise ArgumentError.new("Stereo buffer requires an even number of samples") unless output.size.even?
      frames = output.size // 2
      finish = @sample_clock + frames.to_u64
      output.fill(0_f32)

      bus_slices = @buses.map(&.ensure_buffer(output.size))

      @voices.each do |voice, state|
        if state.start < finish
          offset = state.start > @sample_clock ? (state.start - @sample_clock).to_i : 0
          if ended = mix(state, bus_slices[state.bus], offset, frames)
            error = state.is_a?(Streaming) ? state.error : nil
            @finished << Completion.new(voice, error ? CompletionKind::Failed : CompletionKind::Finished, @sample_clock + ended.to_u64, error)
          end
        end
      end

      # Process buses bottom-up (children always have index > parent):
      # apply insert DSP effects, apply bus gain / ramp, measure peak & RMS,
      # and sum into parent bus (or into `output` for master bus 0).
      (@buses.size - 1).downto(0) do |bus_idx|
        group = @buses[bus_idx]
        buf = bus_slices[bus_idx]
        group.effects.each { |effect| effect.process(buf, @sample_rate) }
        apply_bus_gain(group, buf, frames, finish)
        group.meter = measure_meter(buf, frames)
        if bus_idx == 0
          output.copy_from(buf)
        else
          parent_buf = bus_slices[group.parent]
          buf.size.times { |idx| parent_buf[idx] += buf[idx] }
        end
      end

      @finished.sort_by!(&.sample_frame)
      @finished.each do |event|
        state = @voices.delete(event.voice)
        state.close if state.is_a?(Streaming)
        @events << event
      end
      @finished.clear
      output.map! { |sample| sample.clamp(-1_f32, 1_f32) }
      @sample_clock = finish
    end

    private def apply_bus_gain(group : Group, buf : Slice(Float32), frames : Int32, finish : UInt64) : Nil
      if ramp = group.ramp
        frames.times do |frame|
          gain = ramp.value_at(@sample_clock + frame.to_u64)
          idx = frame * 2
          buf[idx] *= gain
          buf[idx + 1] *= gain
        end
        group.gain = ramp.value_at(finish)
        group.ramp = nil if ramp.finished?(finish)
      elsif group.gain != 1_f32
        gain = group.gain
        buf.size.times { |idx| buf[idx] *= gain }
      end
    end

    private def measure_meter(buf : Slice(Float32), frames : Int32) : BusMeter
      return BusMeter.new if frames == 0
      peak_l = 0_f32
      peak_r = 0_f32
      sum_l = 0.0
      sum_r = 0.0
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
      BusMeter.new(peak_l, peak_r, ::Math.sqrt(sum_l / frames).to_f32, ::Math.sqrt(sum_r / frames).to_f32)
    end

    private def mix(state : Playback, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      pan_left = 1_f32 - {state.pan, 0_f32}.max
      pan_right = 1_f32 + {state.pan, 0_f32}.min
      step = state.pitch.to_f64 * state.sound.sample_rate / sample_rate
      cursor = state.cursor
      limit = state.limit
      loop_frames = state.loop_frames
      ramp = state.ramp
      while offset < frames
        frame_clock = @sample_clock + offset.to_u64
        current_gain = ramp ? ramp.value_at(frame_clock) : state.gain
        left = current_gain * pan_left
        right = current_gain * pan_right
        frame = cursor.to_i
        next_frame = frame + 1
        if next_frame == limit
          next_frame = loop_frames ? loop_frames[0] : frame
        end
        fraction = (cursor - frame).to_f32
        index = offset * 2
        current_left = state.sound.sample(frame, 0)
        current_right = state.sound.sample(frame, 1)
        output[index] += (current_left + (state.sound.sample(next_frame, 0) - current_left) * fraction) * left
        output[index + 1] += (current_right + (state.sound.sample(next_frame, 1) - current_right) * fraction) * right
        offset += 1
        cursor += step
        if cursor >= limit
          return offset unless loop_frames
          first, last = loop_frames
          cursor = first + (cursor - first) % (last - first)
        end
      end
      if ramp
        finish = @sample_clock + frames.to_u64
        state.gain = ramp.value_at(finish)
        state.ramp = nil if ramp.finished?(finish)
      end
      state.cursor = cursor
      nil
    end

    private def mix(state : Streaming, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      gain = if ramp = state.ramp
               finish = @sample_clock + frames.to_u64
               val = ramp.value_at(@sample_clock + (frames // 2).to_u64)
               state.gain = ramp.value_at(finish)
               state.ramp = nil if ramp.finished?(finish)
               val
             else
               state.gain
             end
      left = gain * (1_f32 - {state.pan, 0_f32}.max)
      right = gain * (1_f32 + {state.pan, 0_f32}.min)
      state.mix(output, offset, frames, left, right)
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

    private def playback(voice : Voice) : Playback | Streaming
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
