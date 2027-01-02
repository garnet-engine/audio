require "json"

module Garnet::Audio
  alias PatternPoint = Kino::Mixer::PatternPoint
  alias BankDynamics = Kino::Mixer::BankDynamics
  alias BankPattern = Kino::Mixer::BankPattern

  alias BankAttempt = Kino::Mixer::Session::BankAttempt
  alias BankPlayback = Kino::Mixer::Session::BankPlayback
end
