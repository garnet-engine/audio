require "garnet-content"
require "garnet-jobs/release_queue"

{% if flag?(:darwin) %}
  @[Link(framework: "CoreFoundation")]
  @[Link(framework: "CoreAudio")]
  @[Link(framework: "AudioToolbox")]
  {% if flag?(:ios) || flag?(:tvos) || flag?(:visionos) %}
    @[Link(framework: "AVFoundation")]
    @[Link(framework: "Foundation")]
  {% end %}
{% elsif flag?(:linux) %}
  @[Link("dl")]
  @[Link("pthread")]
  @[Link("m")]
{% end %}
{% if flag?(:win32) %}
  # miniaudio loads its Windows backends (WASAPI, DirectSound, WinMM) and
  # ole32 at run time, so the archive needs no import libraries.
  @[Link(ldflags: "\"#{__DIR__}/../native/build/garnet-audio.lib\"")]
{% else %}
  @[Link(ldflags: "#{__DIR__}/../native/build/libgarnet-audio.a")]
{% end %}
lib GarnetMiniaudio
  fun decoder_open = ga_decoder_open(bytes : UInt8*, size : LibC::SizeT, rate : UInt32, result : Int32*) : Void*
  fun decoder_open_file = ga_decoder_open_file(path : UInt8*, rate : UInt32, result : Int32*) : Void*
  fun decoder_seek = ga_decoder_seek(decoder : Void*, frame : UInt64) : Int32
  fun decoder_read = ga_decoder_read(decoder : Void*, samples : Float32*, frames : UInt32, count : UInt32*) : Int32
  fun decoder_close = ga_decoder_close(decoder : Void*)
  fun output_open = ga_output_open(rate : UInt32, capacity : UInt32, result : Int32*) : Void*
  fun output_start = ga_output_start(output : Void*) : Int32
  fun output_stop = ga_output_stop(output : Void*) : Int32
  fun output_available = ga_output_available(output : Void*) : UInt32
  fun output_write = ga_output_write(output : Void*, samples : Float32*, frames : UInt32) : UInt32
  fun output_stats = ga_output_stats(output : Void*, consumed : UInt64*, underrun : UInt64*)
  fun output_close = ga_output_close(output : Void*)
end

# Base class for every error raised by Garnet shards.
#
# Each shard raises its own `Error` subclass (for example
# `Garnet::Physics::Error`), so `rescue Garnet::Error` catches any engine
# failure. `ArgumentError` stays reserved for invalid arguments. Shards that
# do not depend on one another each reopen this class with this same
# declaration, so whichever loads first defines it.
class Garnet::Error < Exception
end

module Garnet::Audio
  SAMPLE_RATE = 48_000

  # Base class for errors raised by `garnet-audio`, such as device failures
  # or use of a closed device.
  class Error < Garnet::Error
  end

  def self.check_rate(rate : Int32) : Nil
    unless (8_000..384_000).includes?(rate)
      raise ArgumentError.new("Audio sample rate must be within 8000 and 384000 Hz")
    end
  end
end

require "./garnet-audio/sound"
require "./garnet-audio/dsp"
require "./garnet-audio/mixer_config"
require "./garnet-audio/mixer"
require "./garnet-audio/device"
require "./garnet-audio/spatial"
require "./garnet-audio/variation_bank"
require "./garnet-audio/adaptive_music"

Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("sound", [".wav", ".flac", ".mp3"], Garnet::Audio::Sound))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("mixer", [".mixer.json"], Garnet::Audio::MixerConfig))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("sfxbank", [".sfxbank.json"], Garnet::Audio::SfxBank))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("music", [".music.json"], Garnet::Audio::AdaptiveMusic))
