module Garnet::Audio
  # Counters from a running `Device`.
  record PlaybackStats, consumed_frames : UInt64, underrun_frames : UInt64

  # The caller produces samples. The miniaudio device consumes them natively.
  #
  # Thread ownership: the thread that creates a device owns it; every method
  # must run there. The native callback thread only reads the preallocated
  # PCM ring. Call `#close` when done: a device that is only garbage
  # collected is released later, on the owner thread, the next time it calls
  # `Garnet::ReleaseQueue.drain_current` (the plugin's mixer thread does so
  # every tick, a World thread every frame). To keep audio independent of the game loop,
  # create the device and its `Mixer` on a dedicated thread, as
  # `Audio::Plugin` does, and pump from there.
  class Device
    @native = Pointer(Void).null
    @owner = Thread.current
    # Output sample rate in Hz.
    getter sample_rate : Int32
    # Native ring capacity in stereo frames.
    getter capacity : Int32

    def initialize(@sample_rate = SAMPLE_RATE, @capacity : Int32 = 4096)
      Audio.check_rate(sample_rate)
      unless (256..65_536).includes?(@capacity)
        raise ArgumentError.new("Audio device capacity must be within 256 and 65536 frames")
      end
      @buffer = Slice(Float32).new(@capacity * 2)
      @native = GarnetMiniaudio.output_open(sample_rate.to_u32, @capacity.to_u32, out result)
      raise Error.new("Audio device could not open (#{result})") if @native.null?
    end

    # Starts native consumption of the queued PCM.
    def start : Nil
      check_result(GarnetMiniaudio.output_start(handle), "start")
    end

    # Suspends native consumption, keeping queued PCM.
    def stop : Nil
      check_result(GarnetMiniaudio.output_stop(handle), "stop")
    end

    # Renders enough frames from *mixer* to reach a queue depth of *target_frames*.
    #
    # Returns the number of stereo frames written, possibly zero. Call on the
    # device owner thread with a mixer configured for the same sample rate.
    def pump(mixer : Mixer, target_frames : Int32 = {@capacity, 2048}.min) : Int32
      native = handle
      unless mixer.sample_rate == sample_rate && (0..@capacity).includes?(target_frames)
        raise ArgumentError.new("Mixer format or target queue depth does not match audio device")
      end
      queued = @capacity - GarnetMiniaudio.output_available(native).to_i
      count = target_frames - queued
      return 0 if count <= 0
      block = @buffer[0, count * 2]
      mixer.render(block)
      written = GarnetMiniaudio.output_write(native, block.to_unsafe, count.to_u32).to_i
      raise Error.new("Audio device PCM ring could not accept the rendered block") unless written == count
      written
    end

    # Returns the number of stereo frames queued for the native callback.
    def queued_frames : Int32
      @capacity - GarnetMiniaudio.output_available(handle).to_i
    end

    # Returns consumption and underrun counters.
    def stats : PlaybackStats
      GarnetMiniaudio.output_stats(handle, out consumed, out underrun)
      PlaybackStats.new(consumed, underrun)
    end

    # Stops and releases the device. Call on the owner thread. Repeated calls
    # have no effect; later device calls raise `Audio::Error`.
    def close : Nil
      check_owner
      release
    end

    # Reports whether `#close` has run.
    def closed? : Bool
      @native.null?
    end

    # Leak backstop only: defers the native close to the owner thread.
    #
    # Finalizers run on whichever registered thread happens to collect, so
    # this captures the native pointer (never `self`) and enqueues the close
    # on the owner's `Garnet::ReleaseQueue`.
    def finalize
      native = @native
      return if native.null?
      @native = Pointer(Void).null
      Garnet::ReleaseQueue.for(@owner).enqueue { GarnetMiniaudio.output_close(native) }
    end

    private def release
      native, @native = @native, Pointer(Void).null
      GarnetMiniaudio.output_close(native) unless native.null?
    end

    private def handle : Void*
      check_owner
      raise Error.new("Audio device is closed") if @native.null?
      @native
    end

    private def check_owner
      raise Error.new("Audio device belongs to its creating thread") unless Thread.current.same?(@owner)
    end

    private def check_result(result : Int32, operation : String)
      raise Error.new("Audio device could not #{operation} (#{result})") unless result == 0
    end
  end
end
