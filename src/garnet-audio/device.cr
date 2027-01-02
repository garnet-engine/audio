module Garnet::Audio
  alias PlaybackStats = Kino::Device::PlaybackStats

  # Thin Garnet wrapper over `Kino::Device::Device`, preserving thread-owner
  # `Garnet::ReleaseQueue` finalization and `Garnet::Audio::Error` semantics.
  class Device
    @inner : Kino::Device::Device?
    @owner = Thread.current
    @buffer : Slice(Float32)

    getter sample_rate : Int32
    getter capacity : Int32

    def initialize(@sample_rate : Int32 = SAMPLE_RATE, @capacity : Int32 = 4096,
                   *, device_id : DeviceId? = nil, backend : Backend = Backend::System)
      @inner = begin
        Kino::Device::Device.new(@sample_rate, capacity: @capacity, device_id: device_id, backend: backend)
      rescue ex : Kino::Device::Error
        raise Error.new(ex.message)
      end
      @buffer = Slice(Float32).new(@capacity * 2)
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

    def pump(mixer : Mixer, target_frames : Int32 = {@capacity, 2048}.min) : Int32
      dev = active
      unless mixer.sample_rate == @sample_rate && (0..@capacity).includes?(target_frames)
        raise ArgumentError.new("Mixer format or target queue depth does not match audio device")
      end
      count = target_frames - dev.queued_frames
      return 0 if count <= 0
      block = @buffer[0, count * 2]
      mixer.render(block)
      written = dev.write_frames(block)
      raise Error.new("Audio device PCM ring could not accept the rendered block") unless written == count
      written
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def queued_frames : Int32
      active.queued_frames
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def available_frames : Int32
      active.available_frames
    rescue ex : Kino::Device::Error
      raise Error.new(ex.message)
    end

    def stats : PlaybackStats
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

    private def active : Kino::Device::Device
      check_owner
      @inner || raise Error.new("Audio device is closed")
    end

    private def check_owner : Nil
      raise Error.new("Audio device belongs to its creating thread") unless Thread.current.same?(@owner)
    end
  end
end
