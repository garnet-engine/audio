require "json"

module Garnet::Audio
  alias MusicSection = Kino::Mixer::MusicSection
  alias MusicPlaylist = Kino::Mixer::MusicPlaylist

  class PlaylistSource < Kino::Audio::PlaylistSource
    protected def playlist_error(message) : Exception
      Error.new(message)
    end
  end
end
