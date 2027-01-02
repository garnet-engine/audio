module Garnet::Audio
  # Thin Garnet wrapper over `Kino::Device::Recording` adding `#to_sound`
  # and `Garnet::Audio::Error` translation.
  class Recording
    @inner : Kino::Device::Recording

    def initialize(sample_rate : Int32, channels : Int32, max_frames : Int32 = sample_rate * 600)
      @inner = begin
        Kino::Device::Recording.new(sample_rate, channels, max_frames)
      rescue ex : Kino::Device::Error
        raise Error.new(ex.message)
      end
    end

    def self.new(capture : Capture, max_frames : Int32 = capture.sample_rate * 600) : Recording
      new(capture.sample_rate, capture.channels, max_frames)
    end

    def sample_rate : Int32
      @inner.sample_rate
    end

    def channels : Int32
      @inner.channels
    end

    def max_frames : Int32
      @inner.max_frames
    end

    def frames : Int32
      @inner.frames
    end

    def duration : Time::Span
      @inner.duration
    end

    def full? : Bool
      @inner.full?
    end

    def empty? : Bool
      @inner.empty?
    end

    def samples : Slice(Float32)
      @inner.samples
    end

    def pull(capture : Capture) : Int32
      @inner.pull(capture.kino_capture)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def append(input : Slice(Float32)) : Int32
      @inner.append(input)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def clear : Nil
      @inner.clear
    end

    def to_sound : Sound
      Sound.new(@inner.to_stereo, @inner.sample_rate)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def write_wav(io : IO, bits : Int32 = 16) : Nil
      @inner.write_wav(io, bits)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def write_wav(path : String | Path, bits : Int32 = 16) : Nil
      @inner.write_wav(path, bits)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end
  end
end
