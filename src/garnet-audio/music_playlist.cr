require "json"

module Garnet::Audio
  # Entry and length use the recording's own beat grid. A nil length
  # continues through the last decoded sample.
  record MusicSection, name : String, sound : String, bpm : Float64,
    entry_beats : Float64 = 0.0, length_beats : Float64? = nil do
    def validate
      raise ArgumentError.new("Choose a section name and clip") if name.blank? || sound.blank?
      raise ArgumentError.new("Invalid section tempo") unless bpm.finite? && bpm > 0
      raise ArgumentError.new("Invalid entry beat") unless entry_beats.finite? && entry_beats >= 0
      if (length = length_beats) && !(length.finite? && length > 0)
        raise ArgumentError.new("Invalid section length")
      end
    end

    def to_json_any
      data = JSON.parse({name: name, sound: sound, bpm: bpm, entry_beats: entry_beats}.to_json)
      length_beats.try { |length| data.as_h["length_beats"] = JSON::Any.new(length) }
      data
    end

    def self.from_json_any(data)
      entry = data["entry_beats"]?
      length = data["length_beats"]?
      new(data["name"].as_s, data["sound"].as_s, number(data["bpm"]),
        entry ? number(entry) : 0.0, length ? number(length) : nil)
    end

    private def self.number(value)
      value.as_f? || value.as_i64.to_f64
    end
  end

  class MusicPlaylist
    MAX_SECTIONS = 64

    getter sections : Array(MusicSection)
    getter? loop : Bool

    def initialize(@sections : Array(MusicSection), @loop = false)
      unless (1..MAX_SECTIONS).includes?(@sections.size)
        raise ArgumentError.new("A playlist needs 1 to #{MAX_SECTIONS} sections")
      end
      names = Set(String).new
      @sections.each do |section|
        section.validate
        raise ArgumentError.new("Duplicate section #{section.name}") unless names.add?(section.name)
      end
    end

    def sounds
      @sections.map(&.sound).uniq!
    end

    def to_json_any
      JSON.parse({sections: @sections.map(&.to_json_any), loop: @loop}.to_json)
    end

    def self.from_json_any(data)
      new(data["sections"].as_a.map { |item| MusicSection.from_json_any(item) }, data["loop"]?.try(&.as_bool) || false)
    end
  end

  # One mixer voice, with all files opened before playback. Boundaries
  # split the output buffer directly, independent of the game update rate.
  class PlaylistSource < SoundSource
    private record Part, section : MusicSection, first : Int64, duration : Float64, beat : Float64
    @parts : Array(Part)
    @files = [] of File
    @decoders = {} of String => Kino::Audio::Decoder
    @loop : Bool
    @index = 0
    @carry = 0.0
    @limit = 0_i64
    @jump_at = 0_i64
    @queued : Int32?
    getter position = 0_i64
    getter? finished : Bool = false

    def initialize(playlist : MusicPlaylist, streams : Hash(String, MusicStream), @sample_rate : Int32 = SAMPLE_RATE,
                   *, @beats_per_bar : Int32 = 4, start : Int32 = 0)
      Audio.check_rate(@sample_rate)
      raise ArgumentError.new("Invalid beats per bar") unless @beats_per_bar > 0
      raise ArgumentError.new("Unknown start section") unless playlist.sections[start]? && start >= 0
      @loop = playlist.loop?
      @parts = playlist.sections.map do |section|
        stream = streams[section.sound]? || raise ArgumentError.new("Missing playlist sound #{section.sound}")
        part(section, stream)
      end
      begin
        playlist.sounds.each do |sound|
          file = File.open(streams[sound].path, "rb")
          @files << file
          @decoders[sound] = Kino::Audio::Decoder.new(file, sample_rate: @sample_rate, channels: 2)
        end
        enter(start)
      rescue ex
        close
        raise ex
      end
    end

    private def part(section, stream)
      unless (frames = stream.frames) && stream.sample_rate == @sample_rate
        raise ArgumentError.new("Measure #{section.sound} at #{@sample_rate} Hz before playback")
      end
      beat = @sample_rate * 60.0 / section.bpm
      first = (section.entry_beats * beat).round
      raise ArgumentError.new("Entry outside #{section.name}") unless first.finite? && first < frames
      remaining = frames - first.to_i64
      duration = section.length_beats.try { |length| length * beat } || remaining.to_f64
      unless beat.finite? && beat >= 1 && duration >= 1 && duration.round <= remaining
        raise ArgumentError.new("Length outside #{section.name}")
      end
      Part.new(section, first.to_i64, {duration, remaining.to_f64}.min, beat)
    end

    def current : MusicSection
      @parts[@index].section
    end

    def queued : MusicSection?
      @queued.try { |index| @parts[index].section }
    end

    def remaining : Int64
      @finished ? 0_i64 : (@queued ? @jump_at : @limit) - @position
    end

    # Replace a pending jump using the outgoing section's tempo. A grid
    # boundary past the recording falls back to the section's end.
    def queue(name : String, grid : String = "end") : Nil
      raise ArgumentError.new("Playlist is finished") if @finished
      index = @parts.index { |item| item.section.name == name } || raise ArgumentError.new("Unknown section #{name}")
      @jump_at = case grid
                 when "end" then @limit
                 when "beat", "bar"
                   period = @parts[@index].beat * (grid == "bar" ? @beats_per_bar : 1)
                   next_grid = ((@position / period).floor + 1) * period
                   next_grid += period if next_grid.round <= @position
                   {next_grid.round, @limit.to_f64}.min.to_i64
                 else raise ArgumentError.new("Choose beat, bar or end")
                 end
      @queued = index
    end

    def cancel_jump : Nil
      @queued = nil
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Playlist sample rate changed") unless sample_rate == @sample_rate
      written = 0
      while !@finished && written < output.size // 2
        count = {remaining, output.size // 2 - written, 4096}.min.to_i
        frames = @decoders[current.sound].read(output[written * 2, count * 2])
        raise Error.new("Unexpected end of #{current.sound}") if frames == 0
        written += frames
        @position += frames
        advance if remaining == 0
      end
      written
    end

    private def advance
      target = @queued || @index + 1
      @queued = nil
      @carry = 0.0 if @position < @limit
      if target == @parts.size && !@loop
        @finished = true
      else
        enter(target % @parts.size)
      end
    end

    private def enter(index)
      @index = index
      @position = 0_i64
      part = @parts[index]
      decoder = @decoders[part.section.sound]
      decoder.seek(part.first) unless decoder.current_frame == part.first
      # Carry fractional beats across sections instead of accumulating
      # a rounded frame of drift on every repeat.
      exact = part.duration + @carry
      @limit = (exact + 0.5).floor.to_i64
      @carry = exact - @limit
    end

    def close : Nil
      @finished = true
      @queued = nil
      @decoders.clear
      @files.each(&.close)
      @files.clear
    end
  end
end
