module Garnet::Audio
  alias AcousticZone = Kino::Mixer::Session::WorldZone
  alias AcousticMap = Kino::Mixer::Session::WorldMap
  alias ZonePlayback = Kino::Mixer::Session::ZoneTransitions(AcousticMap)
end
