module Garnet::Audio
  # Stores an owned copy of interleaved stereo samples at a fixed rate in Hz.
  class Sound
    getter sample_rate : Int32
    @samples : Slice(Float32)

    def initialize(samples : Slice(Float32), @sample_rate = SAMPLE_RATE)
      Audio.check_rate(sample_rate)
      unless !samples.empty? && samples.size.even? && samples.all? { |sample| sample.finite? && sample.abs <= 1_f32 }
        raise ArgumentError.new("Sound requires nonempty interleaved stereo samples in [-1, 1]")
      end
      @samples = samples.dup
    end

    def frames : Int32
      @samples.size // 2
    end

    # A read-only view of the interleaved stereo samples, for waveform
    # display and analysis.
    def samples : Slice(Float32)
      Slice.new(@samples.to_unsafe, @samples.size, read_only: true)
    end

    # Decode a short in-memory asset off the audio callback.
    def self.decode(bytes : Bytes, sample_rate : Int32 = SAMPLE_RATE, max_frames : Int32 = 2_880_000) : Sound
      Audio.check_rate(sample_rate)
      unless max_frames > 0 && max_frames <= Int32::MAX // 2
        raise ArgumentError.new("Invalid audio decode frame limit")
      end
      decoder = GarnetMiniaudio.decoder_open(bytes.to_unsafe, LibC::SizeT.new(bytes.size), sample_rate.to_u32, out result)
      raise Error.new("Audio decoder could not open input (#{result})") if decoder.null?
      begin
        samples = [] of Float32
        block = Slice(Float32).new(2048)
        loop do
          requested = {max_frames - samples.size // 2 + 1, 1024}.min
          result = GarnetMiniaudio.decoder_read(decoder, block.to_unsafe, requested.to_u32, out frames)
          raise Error.new("Audio decoding failed (#{result})") unless result == 0
          break if frames == 0
          if samples.size // 2 + frames.to_i > max_frames
            raise Error.new("Audio exceeds the requested decode frame limit")
          end
          block[0, frames.to_i * 2].each do |sample|
            raise Error.new("Decoded audio contains nonfinite samples") unless sample.finite?
            samples << sample.clamp(-1_f32, 1_f32)
          end
        end
        raise Error.new("Decoded audio is empty") if samples.empty?
        Sound.new(Slice.new(samples.to_unsafe, samples.size), sample_rate)
      ensure
        GarnetMiniaudio.decoder_close(decoder)
      end
    end

    # Reads and decodes a short WAV, FLAC or MP3 asset from *source*.
    #
    # Reads the whole source, then decodes it like `.decode`. Use
    # `Mixer#play_stream` for long music instead.
    #
    # ```
    # sound = Garnet::Audio::Sound.load(Garnet::Content::FileSource.new("chime.wav"))
    # ```
    def self.load(source : Content::Source, sample_rate : Int32 = SAMPLE_RATE, max_frames : Int32 = 2_880_000) : Sound
      decode(source.open(&.getb_to_end), sample_rate, max_frames)
    end

    protected def sample(frame : Int32, channel : Int32) : Float32
      @samples[frame * 2 + channel]
    end
  end
end
