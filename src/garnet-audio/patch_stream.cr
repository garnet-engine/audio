module Garnet::Audio
  class PatchSource < SoundSource
    # Per-node cursor. The graph advances monotonically between loops and
    # triggers, so only a rewind needs a seek. Length is discovered at EOF.
    private class ClipStream
      alias Stereo = Tuple(Float32, Float32)
      BLOCK = 4096

      @file : File?
      @decoder : Kino::Audio::Decoder?
      @buffer = Slice(Float32).empty
      @start = 0_i64
      @limit = 0_i64
      @previous : Stereo?
      @first : Stereo = {0_f32, 0_f32}
      getter frames = Int64::MAX

      def initialize(@path : String)
        raise ArgumentError.new("Invalid patch clip path") if @path.includes?('\0')
      end

      def buffer_bytes : Int64
        @buffer.size.to_i64 * sizeof(Float32)
      end

      def open(rate : Int32) : Nil
        file = @file = File.open(@path, "rb")
        decoder = @decoder = Kino::Audio::Decoder.new(file, sample_rate: rate, channels: 2)
        @buffer = Slice(Float32).new(BLOCK * 2)
        raise Error.new("Empty patch clip: #{@path}") unless refill(decoder)
        @first = pair(0)
      rescue ex : IO::Error | Kino::Audio::Error
        raise Error.new("Could not open patch clip: #{@path} (#{ex.message})")
      end

      def close : Nil
        @decoder = nil
        @buffer = Slice(Float32).empty
        @file.try(&.close)
        @file = nil
      end

      def at(index : Int64) : Stereo?
        # Cache the seam so slow loops can look ahead repeatedly without
        # seeking away from the tail until playback actually wraps.
        return @first if index.zero?
        return if index >= @frames
        if index < @start
          return @previous if index == @start - 1
          decoder = @decoder || raise Error.new("Closed patch clip")
          decoder.seek(0_i64)
          @start = @limit = 0_i64
        end
        while index >= @limit
          return unless refill(@decoder || raise Error.new("Closed patch clip"))
        end
        pair((index - @start).to_i)
      end

      private def pair(frame)
        {@buffer[frame * 2], @buffer[frame * 2 + 1]}
      end

      private def refill(decoder)
        # Interpolation can request the previous block's last frame again
        # after looking ahead into this one, especially at fractional speeds.
        previous = pair((@limit - @start).to_i - 1) if @limit > @start
        count = decoder.read(@buffer)
        if count.zero?
          @frames = @limit
          return false
        end
        @previous = previous
        @start = @limit
        @limit += count
        true
      end
    end
  end
end
