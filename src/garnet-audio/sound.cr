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

  # A streaming asset can be much longer than an in-memory Sound. Validate
  # the entire signal in blocks, then keep the original encoded artifact.
  class SoundImporter < Content::Importer
    getter version : Int32
    getter extensions = %w[.wav .aiff .aif .caf .flac .mp3 .ogg .opus .aac .m4a]

    def initialize(*, @version : Int32 = 2, @thumbnail : Proc(Content::Source, JSON::Any, Bytes?)? = nil)
    end

    def kind : String
      "sound"
    end

    def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
      @thumbnail.try(&.call(source, settings))
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      source.open do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: SAMPLE_RATE, channels: 2)
        block = Slice(Float32).new(8192)
        while (count = decoder.read(block)) > 0
          unless block[0, count * 2].all? { |value| value.finite? && value.abs <= 1_f32 }
            raise Error.new("Invalid audio samples")
          end
        end
        raise Error.new("Decoded audio stream is empty") if decoder.current_frame == 0
      end
      super
    rescue ex : Kino::Audio::Error
      raise Error.new("Audio decoding failed: #{ex.message}")
    end
  end
end
