module Garnet::Audio
  # Accumulates captured audio in memory and saves it as WAV or a `Sound`.
  #
  # ```
  # recording = Garnet::Audio::Recording.new(capture)
  # capture.start
  # # Every frame, on the capture's owner thread:
  # recording.pull(capture)
  # # Afterwards:
  # recording.write_wav("take.wav")
  # ```
  class Recording
    getter sample_rate : Int32
    getter channels : Int32
    # Frames after which `pull` and `append` stop accepting input.
    getter max_frames : Int32
    @samples = [] of Float32
    @scratch = Slice(Float32).new(0)

    def initialize(@sample_rate : Int32, @channels : Int32, @max_frames : Int32 = sample_rate * 600)
      Audio.check_rate(sample_rate)
      raise ArgumentError.new("Recording channels must be within 1 and 32") unless (1..32).includes?(channels)
      raise ArgumentError.new("Recording frame limit must be positive") unless max_frames > 0
    end

    # A recording in *capture*'s delivered format.
    def self.new(capture : Capture, max_frames : Int32 = capture.sample_rate * 600) : Recording
      new(capture.sample_rate, capture.channels, max_frames)
    end

    def frames : Int32
      @samples.size // channels
    end

    def duration : Time::Span
      (frames / sample_rate).seconds
    end

    def full? : Bool
      frames >= max_frames
    end

    def empty? : Bool
      @samples.empty?
    end

    # The interleaved samples recorded so far.
    def samples : Slice(Float32)
      Slice.new(@samples.to_unsafe, @samples.size, read_only: true)
    end

    # Drains *capture*'s ring into the recording, up to `max_frames`, and
    # returns the frames appended. Frames beyond the limit stay in the ring.
    def pull(capture : Capture) : Int32
      unless capture.sample_rate == sample_rate && capture.channels == channels
        raise ArgumentError.new("Capture format does not match the recording")
      end
      total = 0
      loop do
        wanted = {capture.available_frames, max_frames - frames}.min
        break if wanted <= 0
        @scratch = Slice(Float32).new(wanted * channels) if @scratch.size < wanted * channels
        count = capture.read(@scratch[0, wanted * channels])
        break if count == 0
        append(@scratch[0, count * channels])
        total += count
      end
      total
    end

    # Appends interleaved *input* up to `max_frames` and returns the frames
    # appended.
    def append(input : Slice(Float32)) : Int32
      raise ArgumentError.new("Recording input must hold whole #{channels}-channel frames") unless input.size % channels == 0
      count = {input.size // channels, max_frames - frames}.min
      return 0 if count <= 0
      input[0, count * channels].each { |sample| @samples << sample }
      count
    end

    def clear : Nil
      @samples.clear
    end

    # Converts to a stereo `Sound` for playback through a `Mixer`. Mono is
    # duplicated to both sides; more than two channels keep the first two.
    # Samples are clamped to [-1, 1] and nonfinite ones become silence.
    def to_sound : Sound
      raise Error.new("Recording is empty") if empty?
      stereo = Slice(Float32).new(frames * 2) do |index|
        frame, side = index.divmod(2)
        Recording.clean(@samples[frame * channels + (channels == 1 ? 0 : side)])
      end
      Sound.new(stereo, sample_rate)
    end

    # Writes a WAV file: 16-bit PCM by default, or 32-bit IEEE float with
    # `bits: 32`. Samples are clamped to [-1, 1] and nonfinite ones written
    # as silence.
    def write_wav(io : IO, bits : Int32 = 16) : Nil
      raise ArgumentError.new("WAV bits must be 16 or 32") unless bits.in?(16, 32)
      float = bits == 32
      bytes_per_sample = bits // 8
      data_size = @samples.size.to_u64 * bytes_per_sample
      fmt_size = float ? 18 : 16
      # RIFF size: "WAVE" + fmt chunk + (fact chunk) + data chunk.
      riff_size = 4 + (8 + fmt_size) + (float ? 12 : 0) + 8 + data_size
      raise Error.new("Recording is too long for a WAV file") if riff_size > UInt32::MAX
      io << "RIFF"
      write32(io, riff_size)
      io << "WAVEfmt "
      write32(io, fmt_size)
      write16(io, float ? 3 : 1)
      write16(io, channels)
      write32(io, sample_rate)
      write32(io, sample_rate * channels * bytes_per_sample)
      write16(io, channels * bytes_per_sample)
      write16(io, bits)
      if float
        write16(io, 0)
        io << "fact"
        write32(io, 4)
        write32(io, frames)
      end
      io << "data"
      write32(io, data_size)
      @samples.each do |sample|
        value = Recording.clean(sample)
        if float
          io.write_bytes(value, IO::ByteFormat::LittleEndian)
        else
          io.write_bytes((value * 32_767_f32).round.to_i16, IO::ByteFormat::LittleEndian)
        end
      end
    end

    def write_wav(path : String | Path, bits : Int32 = 16) : Nil
      File.open(path, "wb") { |file| write_wav(file, bits) }
    end

    protected def self.clean(sample : Float32) : Float32
      sample.finite? ? sample.clamp(-1_f32, 1_f32) : 0_f32
    end

    private def write16(io : IO, value : Int) : Nil
      io.write_bytes(value.to_u16, IO::ByteFormat::LittleEndian)
    end

    private def write32(io : IO, value : Int) : Nil
      io.write_bytes(value.to_u32, IO::ByteFormat::LittleEndian)
    end
  end
end
