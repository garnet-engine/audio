module Garnet::Audio
  alias CaptureStats = Kino::Device::CaptureStats
  alias Meter = Kino::Device::Meter

  # Thin Garnet wrapper over `Kino::Device::Capture`, preserving thread-owner
  # `Garnet::ReleaseQueue` finalization and `Garnet::Audio::Error` semantics.
  class Capture
    MAX_CAPACITY = Kino::Device::Capture::MAX_CAPACITY

    @inner : Kino::Device::Capture?
    @owner = Thread.current

    getter sample_rate : Int32
    getter channels : Int32
    getter capacity : Int32
    getter device_format : SampleFormat
    getter device_channels : Int32
    getter device_sample_rate : Int32

    def initialize(device : DeviceId? = nil, sample_rate : Int32? = SAMPLE_RATE, channels : Int32? = 1,
                   capacity : Int32 = 16_384, backend : Backend = Backend::System)
      cap = begin
        Kino::Device::Capture.new(device, sample_rate, channels, capacity, backend)
      rescue ex : Kino::Device::Error
        raise Error.new(ex.message)
      end
      @inner = cap
      @sample_rate = cap.sample_rate
      @channels = cap.channels
      @capacity = cap.capacity
      @device_format = cap.device_format
      @device_channels = cap.device_channels
      @device_sample_rate = cap.device_sample_rate
    end

    def self.headless(sample_rate : Int32 = SAMPLE_RATE, channels : Int32 = 1, capacity : Int32 = 16_384) : Capture
      new(inner: Kino::Device::Capture.headless(sample_rate, channels, capacity))
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    protected def initialize(*, inner : Kino::Device::Capture)
      @inner = inner
      @sample_rate = inner.sample_rate
      @channels = inner.channels
      @capacity = inner.capacity
      @device_format = inner.device_format
      @device_channels = inner.device_channels
      @device_sample_rate = inner.device_sample_rate
    end

    def headless? : Bool
      active.headless?
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def start : Nil
      active.start
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def stop : Nil
      active.stop
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def started? : Bool
      active.started?
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def available_frames : Int32
      active.available_frames
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def read(buffer : Slice(Float32)) : Int32
      active.read(buffer)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def inject(samples : Slice(Float32)) : Int32
      active.inject(samples)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def meter : Meter
      active.meter
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def stats : CaptureStats
      active.stats
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def close : Nil
      check_owner
      inner, @inner = @inner, nil
      inner.try(&.close)
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def closed? : Bool
      if inner = @inner
        inner.closed?
      else
        true
      end
    end

    def finalize
      inner = @inner
      return unless inner
      @inner = nil
      Garnet::ReleaseQueue.for(@owner).enqueue do
        inner.close
        Kino::Device::ReleaseQueue.drain_current
      end
    end

    protected def kino_capture : Kino::Device::Capture
      active
    end

    private def active : Kino::Device::Capture
      check_owner
      @inner || raise Error.new("Audio capture is closed")
    end

    private def check_owner : Nil
      raise Error.new("Audio capture belongs to its creating thread") unless Thread.current.same?(@owner)
    end
  end
end
