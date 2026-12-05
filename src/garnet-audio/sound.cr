module Garnet::Audio
  # Stores an owned copy of raw interleaved stereo PCM samples at a fixed rate in Hz.
  # Encoded audio streams (WAV, AIFF, CAF, FLAC, MP3, Ogg Vorbis, Opus, AAC, M4A/ALAC)
  # are decoded to raw PCM by `Kino::Audio`.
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

    # Decodes an encoded audio `IO` stream into bounded stereo PCM via `Kino::Audio`.
    def self.decode(io : IO, sample_rate : Int32 = SAMPLE_RATE, max_frames : Int32 = 2_880_000) : Sound
      Audio.check_rate(sample_rate)
      unless max_frames > 0 && max_frames <= Int32::MAX // 2
        raise ArgumentError.new("Invalid audio decode frame limit")
      end
      pcm = Kino::Audio.decode(io, sample_rate: sample_rate, channels: 2, max_frames: max_frames)
      Sound.new(pcm.samples, pcm.sample_rate)
    rescue ex : Kino::Audio::Error
      raise Error.new("Audio decoding failed: #{ex.message}")
    end

    # Decodes an in-memory encoded audio asset off the audio callback via `Kino::Audio`.
    def self.decode(bytes : Bytes, sample_rate : Int32 = SAMPLE_RATE, max_frames : Int32 = 2_880_000) : Sound
      decode(IO::Memory.new(bytes, writeable: false), sample_rate: sample_rate, max_frames: max_frames)
    end

    # Reads and decodes a short audio asset from *source* via `Kino::Audio`.
    #
    # ```
    # sound = Garnet::Audio::Sound.load(Garnet::Content::FileSource.new("chime.wav"))
    # ```
    def self.load(source : Content::Source, sample_rate : Int32 = SAMPLE_RATE, max_frames : Int32 = 2_880_000) : Sound
      source.open { |io| decode(io, sample_rate: sample_rate, max_frames: max_frames) }
    end

    protected def sample(frame : Int32, channel : Int32) : Float32
      @samples[frame * 2 + channel]
    end
  end
end
