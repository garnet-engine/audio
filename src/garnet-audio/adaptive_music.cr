require "json"
require "./mixer"
require "./music_transition"
require "./music_playlist"

module Garnet::Audio
  alias MusicStem = Kino::Mixer::MusicStem
  alias MusicState = Kino::Mixer::MusicState
  alias MusicStream = Kino::Mixer::Session::MusicStream
  alias AdaptiveMusicPlayer = Kino::Mixer::Session::AdaptiveMusicPlayer

  class AdaptiveMusic < Kino::Mixer::Session::AdaptiveMusic
    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end
  end
end

struct Kino::Mixer::Session::MusicStream
  def self.measure(path : String, sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE) : self
    measure(path, sample_rate) { }
  end

  def self.measure(path : String, sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE, &) : self
    Kino::Audio.measure_stream(path, sample_rate) { |frame| yield frame }
  rescue ex : Kino::Mixer::PlaybackError
    raise Garnet::Audio::Error.new(ex.message)
  end
end
