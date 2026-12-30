module Garnet::Audio
  # One immutable transport reading at the end of a mix block. Frame counts
  # are on the playlist's resampled timeline, relative to the section entry.
  record PlaylistStatus, cue : Cue, section : String, sound : String, bpm : Float64,
    position : Int64, remaining : Int64, queued : String?, outgoing : String?,
    curve : String?, fade_frames : Int64, fade_remaining : Int64

  class Output
    @playlist_readings : Array(PlaylistStatus)?

    # Play the authored sequence independently of the song's layered stems.
    # Measure the streams at the output sample rate during asset loading.
    def play_playlist(music : AdaptiveMusic, streams : Hash(String, MusicStream), *, start : String? = nil) : Cue
      original = music.playlist || raise ArgumentError.new("No playlist in this song")
      list = MusicPlaylist.new(original.sections.dup, original.loop?)
      index = start ? list.sections.index { |section| section.name == start } : 0
      raise ArgumentError.new("Unknown start section #{start}") unless index
      names = list.sounds.to_set
      files = streams.select { |name, _| names.includes?(name) }
      route = music.bus
      beats = music.beats_per_bar
      # The world can copy a full snapshot without growing storage under
      # the device lock. Games without playlists need no world-side buffer.
      @playlist_readings ||= Array(PlaylistStatus).new(Mixer::DEFAULT_MAX_VOICES)
      cue = next_cue
      send(&.playlist_cue(cue, list, files, route, beats, index))
      cue
    end

    # Replace the pending jump on the current section's beat, bar or end.
    def queue_section(cue : Cue, name : String, grid : String = "end") : Nil
      send(&.queue_section(cue, name, grid))
    end

    # Resume normal section order without cutting off an active fade.
    def cancel_jump(cue : Cue) : Nil
      send(&.cancel_jump(cue))
    end

    # The last published state, or nil before playback starts and after it ends.
    def playlist_status(cue : Cue) : PlaylistStatus?
      @playlist_readings.try &.find { |reading| reading.cue == cue }
    end

    # :nodoc:
    def report_playlists(source : (Engine | Array(PlaylistStatus))? = nil) : Nil
      readings = @playlist_readings || return
      case source
      when Engine
        source.capture_playlists(readings)
      when Array(PlaylistStatus)
        readings.clear
        readings.concat(source)
      else
        readings.clear
      end
    end
  end

  class Engine
    @playlists = {} of Cue => PlaylistSource

    # :nodoc:
    def playlist_cue(cue, list, files, route, beats, index) : Nil
      track(cue) do
        source = PlaylistSource.new(list, files, @mixer.sample_rate, beats_per_bar: beats, start: index)
        begin
          voice = @mixer.play_source(source, bus: asset_bus(route))
        rescue ex
          source.close
          raise ex
        end
        @playlists[cue] = source
        voice
      end
    end

    # :nodoc:
    def queue_section(cue, name, grid) : Nil
      source = @playlists[cue]? || return
      source.queue(name, grid) unless source.finished?
    end

    # :nodoc:
    def cancel_jump(cue) : Nil
      @playlists[cue]?.try(&.cancel_jump)
    end

    # :nodoc:
    def capture_playlists(into : Array(PlaylistStatus)) : Nil
      into.clear
      @playlists.each do |cue, source|
        next if source.finished?
        part = source.current
        prior = source.outgoing
        into << PlaylistStatus.new(cue, part.name, part.sound, part.bpm,
          source.position, source.remaining, source.queued.try(&.name), prior.try(&.name),
          prior.try(&.curve), source.fade_frames, source.fade_remaining)
      end
    end
  end
end
