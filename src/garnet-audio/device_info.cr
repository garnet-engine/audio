module Garnet::Audio
  alias Backend = Kino::Device::Backend
  alias SampleFormat = Kino::Device::SampleFormat
  alias DeviceFormat = Kino::Device::DeviceFormat
  alias DeviceId = Kino::Device::DeviceId
  alias DeviceInfo = Kino::Device::DeviceInfo

  # Lists the playback devices of *backend*. Returns an empty array when the
  # system has no usable audio backend.
  def self.playback_devices(backend : Backend = Backend::System) : Array(DeviceInfo)
    Kino::Device.playback_devices(backend)
  rescue ex : Kino::Device::Error
    raise Error.new(ex.message)
  end

  # Lists the capture (microphone and line-in) devices of *backend*.
  def self.capture_devices(backend : Backend = Backend::System) : Array(DeviceInfo)
    Kino::Device.capture_devices(backend)
  rescue ex : Kino::Device::Error
    raise Error.new(ex.message)
  end
end
