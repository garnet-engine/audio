require "json"
require "./mixer"
require "./bank_pattern"

module Garnet::Audio
  alias SelectionMode = Kino::Mixer::Session::SelectionMode
  alias VariationEntry = Kino::Mixer::VariationEntry
  alias SfxGroup = Kino::Mixer::Session::SfxGroup
  alias BankPlayResult = Kino::Mixer::Session::BankPlayResult
  alias SfxBankPlayer = Kino::Mixer::Session::SfxBankPlayer

  class SfxBank < Kino::Mixer::Session::SfxBank
    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end
