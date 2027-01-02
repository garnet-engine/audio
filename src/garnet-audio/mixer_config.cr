require "json"
require "./dsp"
require "./dsp_advanced"
require "./snapshot_controls"
require "./mix_automation"
require "./acoustic_zones"

module Garnet::Audio
  alias EffectConfig = Kino::Mixer::Session::EffectConfig
  alias SendConfig = Kino::Mixer::Session::SendConfig
  alias BusConfig = Kino::Mixer::Session::BusConfig
  alias MixTarget = Kino::Mixer::MixTarget
  alias MixerSnapshot = Kino::Mixer::Session::MixerSnapshot

  class MixerConfig < Kino::Mixer::Session::Configuration(AcousticMap)
    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end
