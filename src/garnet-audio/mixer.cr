module Garnet::Audio
  alias Bus = Kino::Mixer::Session::Bus
  alias Voice = Kino::Mixer::Session::Voice
  alias SendTrack = Kino::Mixer::Session::SendTrack
  alias BusTap = Kino::Mixer::Session::BusTap
  alias CompletionKind = Kino::Mixer::Session::CompletionKind
  alias Completion = Kino::Mixer::Session::Completion
  alias StreamRegion = Kino::Mixer::StreamRegion

  # Garnet adds content streams, deferred release and profiling to Kino.
  class Mixer < Kino::Audio::Session
    protected def mixer_error(message) : Exception
      Error.new(message)
    end

    protected def stream_class
      Streaming
    end

    def playback_error?(ex : Exception) : Bool
      ex.is_a?(Error) || super
    end

    private class Streaming < Kino::Audio::Session::DecodedStream
      @owner = Thread.current

      protected def stream_error(message) : Exception
        Error.new(message)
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

      {% if flag?(:garnet_profile) %}
        getter read_frames = 0_i64
        getter read_time = Time::Span.zero

        protected def read_input(output : Slice(Float32)) : Int32
          started = Time.instant
          count = super
          @read_time += Time.instant - started
          @read_frames += count
          count
        end
      {% end %}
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
          scheduled += 1 if state.pending_clock || state.start > sample_clock
          case state
          in Playback
            virtual_clips += 1 if state.virtual?
            if @profile_clips.add?(state.sound.object_id)
              clip_bytes += state.sound.frames.to_i64 * 2 * sizeof(Float32)
            end
          in Stream
            streams += 1
            buffer_bytes += state.buffer_bytes
          in SourcePlayback
            sources += 1
          end
        end
        ProfileSnapshot.new(@voices.size, scheduled, streams, sources, clip_bytes,
          buffer_bytes, @render_time, @stream_read_time, @stream_read_frames, virtual_clips)
      end

      def render(output : Slice(Float32)) : Nil
        started = Time.instant
        super
        @render_time += Time.instant - started
      end

      protected def mix_stream(state : Stream, output : Slice(Float32), offset : Int32, frames : Int32) : Int32?
        return super unless state.is_a?(Streaming)
        before_time = state.read_time
        before_frames = state.read_frames
        ended = super
        @stream_read_time += state.read_time - before_time
        @stream_read_frames += state.read_frames - before_frames
        ended
      end
    {% end %}
  end
end
