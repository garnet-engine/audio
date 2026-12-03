module Garnet::Audio
  # Which miniaudio backends a device or enumeration uses.
  #
  # `System` tries the platform's real backends (WASAPI, DirectSound and WinMM
  # on Windows; Core Audio on Apple platforms; PulseAudio, ALSA and JACK on
  # Linux; AAudio and OpenSL ES on Android) and never falls back to a silent
  # device. `Null` is miniaudio's virtual device: it has one default playback
  # and one default capture device, captures silence in real time and needs
  # no hardware, which makes it the backend for headless specs and CI.
  enum Backend
    System = 0
    Null   = 1
  end

  # A device's native sample format, as miniaudio reports it.
  #
  # `Any` means the device accepts every format (virtual devices such as the
  # null backend's). `Capture` always delivers Float32; miniaudio converts
  # from the native format.
  enum SampleFormat
    Any = 0
    U8  = 1
    S16 = 2
    S24 = 3
    S32 = 4
    F32 = 5
  end

  # One native data format a device supports. Zero `channels` or
  # `sample_rate` means any value is supported.
  record DeviceFormat,
    format : SampleFormat,
    channels : Int32,
    sample_rate : Int32,
    exclusive : Bool

  # An opaque, backend-specific device identifier from enumeration.
  #
  # Compare ids with `==`. Ids are only meaningful to the backend that
  # enumerated them, and may change when devices are plugged in or out, so
  # persist a device's `DeviceInfo#name` for user preferences and resolve it
  # against a fresh enumeration.
  struct DeviceId
    getter backend : Backend
    @bytes : Bytes

    def initialize(@backend : Backend, bytes : Bytes)
      unless bytes.size == GarnetMiniaudio.device_id_size
        raise ArgumentError.new("Device id must be #{GarnetMiniaudio.device_id_size} bytes")
      end
      @bytes = bytes.dup
    end

    def ==(other : DeviceId) : Bool
      backend == other.backend && @bytes == other.@bytes
    end

    def hash(hasher)
      @bytes.hash(backend.hash(hasher))
    end

    protected def to_unsafe : UInt8*
      @bytes.to_unsafe
    end
  end

  # A playback or capture device found by `Audio.playback_devices` or
  # `Audio.capture_devices`.
  record DeviceInfo,
    name : String,
    id : DeviceId,
    default : Bool,
    formats : Array(DeviceFormat) do
    def default? : Bool
      default
    end
  end

  # Lists the playback devices of *backend*. Returns an empty array when the
  # system has no usable audio backend.
  def self.playback_devices(backend : Backend = Backend::System) : Array(DeviceInfo)
    enumerate_devices(1, backend)
  end

  # Lists the capture (microphone and line-in) devices of *backend*.
  #
  # Each device's `formats` are its native data formats; a device that
  # refuses the format query reports none. Returns an empty array when the
  # system has no usable audio backend. Listing devices does not open them,
  # so it needs no microphone permission.
  def self.capture_devices(backend : Backend = Backend::System) : Array(DeviceInfo)
    enumerate_devices(2, backend)
  end

  # miniaudio's MA_NO_BACKEND: no backend could create a context.
  private NO_BACKEND_RESULT = -203

  private def self.enumerate_devices(type : Int32, backend : Backend) : Array(DeviceInfo)
    list = GarnetMiniaudio.devices_open(type, backend.value, out result)
    if list.null?
      return [] of DeviceInfo if result == NO_BACKEND_RESULT
      raise Error.new("Audio devices could not be enumerated (#{result})")
    end
    begin
      id_size = GarnetMiniaudio.device_id_size.to_i
      Array(DeviceInfo).new(GarnetMiniaudio.devices_count(list).to_i) do |index|
        i = index.to_u32
        formats = Array(DeviceFormat).new(GarnetMiniaudio.devices_format_count(list, i).to_i) do |format_index|
          GarnetMiniaudio.devices_format(list, i, format_index.to_u32, out format, out channels, out rate, out flags)
          DeviceFormat.new(SampleFormat.new(format), channels.to_i, rate.to_i, flags & 2 != 0)
        end
        id = DeviceId.new(backend, Slice.new(GarnetMiniaudio.devices_id(list, i), id_size))
        DeviceInfo.new(String.new(GarnetMiniaudio.devices_name(list, i)), id,
          GarnetMiniaudio.devices_is_default(list, i) != 0, formats)
      end
    ensure
      GarnetMiniaudio.devices_close(list)
    end
  end
end
