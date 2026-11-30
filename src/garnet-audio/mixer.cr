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
    private class Group
      getter parent : Int32
      property gain : Float32

      def initialize(@parent, @gain)
      end
    end

    private class Playback
      getter sound : Sound, bus : Int32, start : UInt64
      getter loop_frames : Tuple(Int32, Int32)?
      property gain : Float32, pitch : Float32, pan : Float32
      property cursor = 0_f64

      def initialize(@sound, @bus, @start, @gain, @pitch, @pan, @loop_frames)
      end

      def limit : Int32
        @loop_frames.try(&.[1]) || @sound.frames
      end
    end

    private class Streaming
      getter bus : Int32, start : UInt64, error : String?
      property gain : Float32, pan : Float32
      @decoder : Void* = Pointer(Void).null
      # The mixer owner: decoders are only touched on that thread.
      @owner = Thread.current
      @buffer : Slice(Float32)
      @count = 0
      @cursor = 0

      def initialize(path : String, rate : Int32, @bus, @start, @gain, @pan, @loop : Bool, buffer_frames : Int32)
        unless (1..65_536).includes?(buffer_frames) && !path.includes?('\0')
          raise ArgumentError.new("Invalid streaming path or buffer size")
        end
        @buffer = Slice(Float32).new(buffer_frames * 2)
        @decoder = GarnetMiniaudio.decoder_open_file(path, rate.to_u32, out status)
        raise Error.new("Could not open audio stream (#{status}): #{path}") if @decoder.null?
      end

      # Decodes from an in-memory copy of *encoded*.
      def initialize(encoded : Bytes, rate : Int32, @bus, @start, @gain, @pan, @loop : Bool, buffer_frames : Int32)
        raise ArgumentError.new("Invalid streaming buffer size") unless (1..65_536).includes?(buffer_frames)
        @buffer = Slice(Float32).new(buffer_frames * 2)
        @decoder = GarnetMiniaudio.decoder_open(encoded.to_unsafe, LibC::SizeT.new(encoded.size), rate.to_u32, out status)
        raise Error.new("Could not open audio stream (#{status})") if @decoder.null?
      end

      def seek(frame : Int32) : Nil
        raise ArgumentError.new("Negative audio seek") if frame < 0
        status = GarnetMiniaudio.decoder_seek(@decoder, frame.to_u64)
        raise Error.new("Could not seek audio stream (#{status})") unless status == 0
        @count = @cursor = 0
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
        decoder, @decoder = @decoder, Pointer(Void).null
        GarnetMiniaudio.decoder_close(decoder) unless decoder.null?
      end

      # Leak backstop for a mixer dropped without `Mixer#close`: defers the
      # decoder close to the mixer owner thread, capturing only the pointer.
      def finalize
        decoder = @decoder
        return if decoder.null?
        @decoder = Pointer(Void).null
        Garnet::ReleaseQueue.for(@owner).enqueue { GarnetMiniaudio.decoder_close(decoder) }
      end

      private def fill : Nil
        status = GarnetMiniaudio.decoder_read(@decoder, @buffer.to_unsafe, (@buffer.size // 2).to_u32, out count)
        raise Error.new("Could not read audio stream (#{status})") unless status == 0
        @count = count.to_i
        @cursor = 0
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
      @buses[bus.index].gain = gain
    end

    def gain(voice : Voice, gain : Number) : Nil
      gain = gain.to_f32
      check_gain(gain)
      playback(voice).gain = gain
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
      @buses.each_with_index do |bus, index|
        @effective[index] = index == 0 ? bus.gain : bus.gain * @effective[bus.parent]
      end
      @voices.each do |voice, state|
        if state.start < finish
          offset = state.start > @sample_clock ? (state.start - @sample_clock).to_i : 0
          if ended = mix(state, output, offset, frames)
            error = state.is_a?(Streaming) ? state.error : nil
            @finished << Completion.new(voice, error ? CompletionKind::Failed : CompletionKind::Finished, @sample_clock + ended.to_u64, error)
          end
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

    private def mix(state : Playback, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      gain = state.gain * @effective[state.bus]
      left = gain * (1_f32 - {state.pan, 0_f32}.max)
      right = gain * (1_f32 + {state.pan, 0_f32}.min)
      step = state.pitch.to_f64 * state.sound.sample_rate / sample_rate
      cursor = state.cursor
      limit = state.limit
      loop_frames = state.loop_frames
      while offset < frames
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
      state.cursor = cursor
      nil
    end

    private def mix(state : Streaming, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
      gain = state.gain * @effective[state.bus]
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
