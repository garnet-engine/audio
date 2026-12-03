module Garnet::Audio
  # Counters from a `Capture`: every frame the device delivered, and the
  # frames dropped because the ring was full (the owner did not read fast
  # enough).
  record CaptureStats, captured_frames : UInt64, overrun_frames : UInt64

  # Input level over one metering window: the largest sample magnitude and
  # the root mean square of every sample (all channels) delivered since the
  # previous `Capture#meter` call. Both are linear in [0, 1] for normalized
  # input; `frames` is the window length.
  record Meter, peak : Float32, rms : Float32, frames : UInt64 do
    # Peak in dBFS; `-Float32::INFINITY` for silence.
    def peak_db : Float32
      Meter.decibels(peak)
    end

    # RMS in dBFS; `-Float32::INFINITY` for silence.
    def rms_db : Float32
      Meter.decibels(rms)
    end

    # Whether any sample reached full scale.
    def clipped? : Bool
      peak >= 1_f32
    end

    def self.decibels(level : Float32) : Float32
      level > 0_f32 ? 20_f32 * ::Math.log10(level) : -Float32::INFINITY
    end
  end

  # Records from a microphone or other input device into a lock-free ring.
  #
  # The realtime callback converts input to interleaved Float32, writes it to
  # a preallocated single-producer ring and updates the meter atomics; it
  # never allocates or locks. The owner thread pulls: `read` drains the ring,
  # `meter` and `stats` sample the atomics. Read at least once per
  # `capacity` frames or input is dropped and counted as overrun.
  #
  # Thread ownership matches `Device`: the creating thread owns the capture
  # and every method must run there. Call `#close` when done; a capture that
  # is only garbage collected is closed later on the owner thread by
  # `Garnet::ReleaseQueue.drain_current`.
  #
  # Opening a real device needs microphone permission on macOS, iOS and
  # Android (see the README). Without one, or without any input device,
  # `Capture.new` raises `Audio::Error`.
  #
  # ```
  # capture = Garnet::Audio::Capture.new(channels: 1)
  # buffer = Slice(Float32).new(1024 * capture.channels)
  # capture.start
  # # Every frame:
  # frames = capture.read(buffer)
  # level = capture.meter.rms_db
  # ```
  class Capture
    # Largest ring, in frames.
    MAX_CAPACITY = 1 << 20

    @native = Pointer(Void).null
    @owner = Thread.current
    @square_sum = 0.0
    @metered = 0_u64

    # Delivered sample rate in Hz (miniaudio resamples from the device rate).
    getter sample_rate : Int32
    # Interleaved channels per delivered frame.
    getter channels : Int32
    # Ring capacity in frames.
    getter capacity : Int32
    # The device's own sample format, before conversion to Float32.
    getter device_format : SampleFormat
    # The device's own channel count, before channel conversion.
    getter device_channels : Int32
    # The device's own sample rate, before resampling.
    getter device_sample_rate : Int32

    # Opens *device* (the backend's default capture device when nil).
    #
    # A nil *sample_rate* or *channels* keeps the device's native value;
    # otherwise miniaudio converts. *backend* applies only to the default
    # device: a `DeviceId` carries the backend that enumerated it.
    def initialize(device : DeviceId? = nil, sample_rate : Int32? = SAMPLE_RATE, channels : Int32? = 1,
                   @capacity : Int32 = 16_384, backend : Backend = Backend::System)
      Audio.check_rate(sample_rate) if sample_rate
      Capture.check_channels(channels) if channels
      Capture.check_capacity(capacity)
      backend = device.backend if device
      id = device ? device.to_unsafe : Pointer(UInt8).null
      @native = GarnetMiniaudio.capture_open(backend.value, id, (sample_rate || 0).to_u32,
        (channels || 0).to_u32, capacity.to_u32, out result)
      raise Error.new("Audio capture device could not open (#{result})") if @native.null?
      @headless = false
      GarnetMiniaudio.capture_format(@native, out rate, out count, out format, out device_count, out device_rate)
      @sample_rate = rate.to_i
      @channels = count.to_i
      @device_format = SampleFormat.new(format)
      @device_channels = device_count.to_i
      @device_sample_rate = device_rate.to_i
    end

    # A capture without a device, fed by `#inject` through the same native
    # producer path the realtime callback uses. Use it for deterministic
    # specs and offline analysis.
    def self.headless(sample_rate : Int32 = SAMPLE_RATE, channels : Int32 = 1, capacity : Int32 = 16_384) : Capture
      new(headless: sample_rate, channels: channels, capacity: capacity)
    end

    protected def initialize(*, headless @sample_rate : Int32, @channels : Int32, @capacity : Int32)
      Audio.check_rate(sample_rate)
      Capture.check_channels(channels)
      Capture.check_capacity(capacity)
      @native = GarnetMiniaudio.capture_open_headless(sample_rate.to_u32, channels.to_u32, capacity.to_u32, out result)
      raise Error.new("Headless audio capture could not open (#{result})") if @native.null?
      @headless = true
      @device_format = SampleFormat::F32
      @device_channels = channels
      @device_sample_rate = sample_rate
    end

    protected def self.check_channels(channels : Int32) : Nil
      raise ArgumentError.new("Capture channels must be within 1 and 32") unless (1..32).includes?(channels)
    end

    protected def self.check_capacity(capacity : Int32) : Nil
      unless (256..MAX_CAPACITY).includes?(capacity)
        raise ArgumentError.new("Capture capacity must be within 256 and #{MAX_CAPACITY} frames")
      end
    end

    # Whether this capture has no device (see `.headless`).
    def headless? : Bool
      @headless
    end

    # Starts delivering input into the ring. Repeated calls have no effect.
    def start : Nil
      result = GarnetMiniaudio.capture_start(handle)
      raise Error.new("Audio capture could not start (#{result})") unless result == 0
    end

    # Stops delivering input, keeping frames already in the ring.
    def stop : Nil
      result = GarnetMiniaudio.capture_stop(handle)
      raise Error.new("Audio capture could not stop (#{result})") unless result == 0
    end

    def started? : Bool
      GarnetMiniaudio.capture_is_started(handle) != 0
    end

    # Frames waiting in the ring.
    def available_frames : Int32
      GarnetMiniaudio.capture_available(handle).to_i
    end

    # Moves up to `buffer.size // channels` frames from the ring into
    # *buffer* and returns how many frames it moved, possibly zero.
    def read(buffer : Slice(Float32)) : Int32
      native = handle
      unless buffer.size % channels == 0
        raise ArgumentError.new("Capture read buffer must hold whole #{channels}-channel frames")
      end
      GarnetMiniaudio.capture_read(native, buffer.to_unsafe, (buffer.size // channels).to_u32).to_i
    end

    # Feeds interleaved *samples* to a headless capture as if the device had
    # delivered them: they are metered, counted and written to the ring.
    # Returns the frames the ring accepted; the rest count as overrun. A
    # stopped capture ignores input and returns zero.
    def inject(samples : Slice(Float32)) : Int32
      native = handle
      raise Error.new("Only a headless capture accepts injected input") unless headless?
      unless samples.size % channels == 0
        raise ArgumentError.new("Injected samples must hold whole #{channels}-channel frames")
      end
      GarnetMiniaudio.capture_inject(native, samples.to_unsafe, (samples.size // channels).to_u32).to_i
    end

    # Returns the level since the previous call and starts a new window.
    def meter : Meter
      GarnetMiniaudio.capture_meter(handle, out peak, out square_sum, out frames)
      window = frames - @metered
      squares = square_sum - @square_sum
      @metered = frames
      @square_sum = square_sum
      samples = window.to_f64 * channels
      rms = samples > 0 ? ::Math.sqrt({squares, 0.0}.max / samples) : 0.0
      Meter.new(peak, rms.to_f32, window)
    end

    def stats : CaptureStats
      GarnetMiniaudio.capture_stats(handle, out captured, out overrun)
      CaptureStats.new(captured, overrun)
    end

    # Stops and releases the device. Call on the owner thread. Repeated calls
    # have no effect; later calls raise `Audio::Error`.
    def close : Nil
      check_owner
      native, @native = @native, Pointer(Void).null
      GarnetMiniaudio.capture_close(native) unless native.null?
    end

    def closed? : Bool
      @native.null?
    end

    # Leak backstop only: defers the native close to the owner thread.
    def finalize
      native = @native
      return if native.null?
      @native = Pointer(Void).null
      Garnet::ReleaseQueue.for(@owner).enqueue { GarnetMiniaudio.capture_close(native) }
    end

    private def handle : Void*
      check_owner
      raise Error.new("Audio capture is closed") if @native.null?
      @native
    end

    private def check_owner
      raise Error.new("Audio capture belongs to its creating thread") unless Thread.current.same?(@owner)
    end
  end
end
