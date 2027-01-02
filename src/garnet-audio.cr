require "garnet-content"
require "garnet-jobs/release_queue"
require "kino"
require "kino-device"
require "kino-dsp"
require "kino-mixer"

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
require "./garnet-audio/sound_source"
# Require MelodyBay after `Sound` and `SoundSource` are defined so its
# `garnet_bridge` registers `AudioBuffer.from_sound` and `GarnetSoundSource`.
require "melody-bay"
require "melody-bay/garnet_bridge"
require "./garnet-audio/patch_source"
require "./garnet-audio/tween"
require "./garnet-audio/clock"
require "./garnet-audio/modulator"
require "./garnet-audio/dsp"
require "./garnet-audio/dsp_advanced"
require "./garnet-audio/mixer_config"
require "./garnet-audio/mixer"
require "./garnet-audio/clip_budget"
require "./garnet-audio/device"
require "./garnet-audio/device_info"
require "./garnet-audio/capture"
require "./garnet-audio/recording"
require "./garnet-audio/spatial"
require "./garnet-audio/variation_bank"
require "./garnet-audio/adaptive_music"

Garnet::Content::Importer.register(Garnet::Audio::SoundImporter.new)
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("mixer", [".mixer.json"], Garnet::Audio::MixerConfig))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("sfxbank", [".sfxbank.json"], Garnet::Audio::SfxBank))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("music", [".music.json"], Garnet::Audio::AdaptiveMusic))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("soundpatch", [".soundpatch.json"], Garnet::Audio::SoundPatch))
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("falloff", [".falloff.json"], Garnet::Audio::Falloff))
