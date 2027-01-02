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
        include Kino::Mixer::StreamProfiling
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
      include Kino::Mixer::SessionProfiling
    {% end %}
  end
end
