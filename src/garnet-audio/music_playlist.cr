require "json"

module Garnet::Audio
  # Entry and length use the recording's own beat grid. A nil length
  # continues through the last decoded sample.
  record MusicSection, name : String, sound : String, bpm : Float64,
    entry_beats : Float64 = 0.0, length_beats : Float64? = nil,
    fade_beats : Float64 = 0.0, curve : String = "equal_power" do
    def validate
      raise ArgumentError.new("Choose a section name and clip") if name.blank? || sound.blank?
      raise ArgumentError.new("Invalid section tempo") unless bpm.finite? && bpm > 0
      raise ArgumentError.new("Invalid entry beat") unless entry_beats.finite? && entry_beats >= 0
      validate_fade
      if (length = length_beats) && !(length.finite? && length > 0)
        raise ArgumentError.new("Invalid section length")
      end
    end

    private def validate_fade
      raise ArgumentError.new("Invalid section fade") unless fade_beats.finite? && fade_beats >= 0
      raise ArgumentError.new("Unknown section fade curve") unless MusicTransition::CURVES.includes?(curve)
    end

    def to_json_any
      data = JSON.parse({name: name, sound: sound, bpm: bpm, entry_beats: entry_beats}.to_json)
      data.as_h["fade_beats"] = JSON::Any.new(fade_beats) if fade_beats > 0
      data.as_h["curve"] = JSON::Any.new(curve) if curve != "equal_power"
      length_beats.try { |length| data.as_h["length_beats"] = JSON::Any.new(length) }
      data
    end

    def self.from_json_any(data)
      entry = data["entry_beats"]?
      length = data["length_beats"]?
      fade = data["fade_beats"]?
      new(data["name"].as_s, data["sound"].as_s, number(data["bpm"]),
        entry ? number(entry) : 0.0, length ? number(length) : nil,
        fade ? number(fade) : 0.0, data["curve"]?.try(&.as_s) || "equal_power")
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
    private record Exit, at : Int64, fade : Int64, target : Int32?, carry : Float64 = 0.0
    @exit = Exit.new(0_i64, 0_i64, nil)
    @spares = {} of String => Kino::Audio::Decoder
    @tail : Kino::Audio::Decoder?
    @scratch = Slice(Float32).empty
    getter outgoing : MusicSection?
    getter fade_frames = 0_i64
    @parts : Array(Part)
    @files = [] of File
    @decoders = {} of String => Kino::Audio::Decoder
    @loop : Bool
    @index = 0
    @carry = 0.0
    @limit = 0_i64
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
          @decoders[sound] = open_decoder(streams[sound])
        end
        # A jump can target the same file, even the same section. Open its
        # second cursor here so rendering never needs to open a file.
        playlist.sections.each do |item|
          @spares[item.sound] ||= open_decoder(streams[item.sound]) if item.fade_beats > 0
        end
        @scratch = Slice(Float32).new(8192) unless @spares.empty?
        enter(start)
      rescue ex
        close
        raise ex
      end
    end

    private def open_decoder(stream)
      file = File.open(stream.path, "rb")
      @files << file
      Kino::Audio::Decoder.new(file, sample_rate: @sample_rate, channels: 2)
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
      @finished ? 0_i64 : @exit.at - @position
    end

    def fade_remaining : Int64
      @outgoing ? @fade_frames - @position : 0_i64
    end

    # Beat and bar jumps start the overlap on the grid. End transitions
    # work backwards from the last available frame instead.
    def queue(name : String, grid : String = "end") : Nil
      raise ArgumentError.new("Playlist is finished") if @finished
      index = @parts.index { |item| item.section.name == name } || raise ArgumentError.new("Unknown section #{name}")
      @exit = plan(index, grid)
      @queued = index
    end

    def cancel_jump : Nil
      return unless @queued
      @queued = nil
      @exit = plan(following, "end")
    end

    private def following
      return @index + 1 if @index + 1 < @parts.size
      0 if @loop
    end

    private def plan(target, grid)
      return Exit.new(@limit, 0_i64, nil) unless target
      part = @parts[@index]
      # Let the current fade finish before another one can begin. Each
      # section advances at least one frame, even on a one-frame loop.
      earliest = {@position + 1, @fade_frames}.max
      available = {@limit - earliest, @parts[target].duration.floor.to_i64 - 1}.min
      overlap = {current.fade_beats * part.beat, available.to_f64}.min
      if grid == "end"
        # Round the actual handoff, not the two durations separately.
        # Replanning a pending jump must leave the end residual intact.
        exact = @limit + @carry - overlap
        at = (exact + 0.5).floor.to_i64.clamp(earliest, @limit)
        return Exit.new(at, @limit - at, target, exact - at)
      end
      unless grid == "beat" || grid == "bar"
        raise ArgumentError.new("Choose beat, bar or end")
      end
      period = part.beat * (grid == "bar" ? @beats_per_bar : 1)
      boundary = (((earliest - 1) / period).floor + 1) * period
      boundary += period if (boundary + 0.5).floor < earliest
      return Exit.new(@limit, 0_i64, target, @carry) if (boundary + 0.5).floor >= @limit
      at = (boundary + 0.5).floor.to_i64
      Exit.new(at, {overlap.round.to_i64, @limit - at}.min, target, boundary - at)
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Playlist sample rate changed") unless sample_rate == @sample_rate
      written = 0
      while !@finished && written < output.size // 2
        count = {remaining, output.size // 2 - written, 4096}.min.to_i
        block = output[written * 2, count * 2]
        frames = @decoders[current.sound].read(block)
        raise Error.new("Unexpected end of #{current.sound}") if frames == 0
        blend(block, frames) if @outgoing
        written += frames
        @position += frames
        finish_fade if @outgoing && @position >= @fade_frames
        advance if remaining == 0
      end
      written
    end

    private def blend(block, frames)
      tail = @tail || return
      section = @outgoing || return
      count = {frames, fade_remaining}.min.to_i
      filled = 0
      while filled < count
        read = tail.read(@scratch[filled * 2, (count - filled) * 2])
        raise Error.new("Unexpected end of #{section.sound}") if read == 0
        filled += read
      end
      equal_power = section.curve == "equal_power"
      count.times do |index|
        t = (@position + index) / @fade_frames
        outgoing_gain = equal_power ? ::Math.cos(t * ::Math::PI * 0.5) : 1.0 - t
        incoming_gain = equal_power ? ::Math.sin(t * ::Math::PI * 0.5) : t
        2.times do |channel|
          i = index * 2 + channel
          block[i] = (@scratch[i] * outgoing_gain + block[i] * incoming_gain).to_f32
        end
      end
    end

    private def finish_fade
      @tail = nil
      @outgoing = nil
      @fade_frames = 0_i64
    end

    private def advance
      @queued = nil
      unless target = @exit.target
        @finished = true
        return
      end
      @carry = @exit.carry
      if @exit.fade > 0
        @outgoing = current
        @fade_frames = @exit.fade
        sound = current.sound
        @tail = @decoders[sound]
        if sound == @parts[target].section.sound
          @decoders[sound], @spares[sound] = @spares[sound], @decoders[sound]
        end
      end
      enter(target)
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
      @limit = (exact + 0.5).floor.to_i64.clamp(1_i64, part.duration.ceil.to_i64)
      @carry = exact - @limit
      @exit = plan(following, "end")
    end

    def close : Nil
      @finished = true
      @queued = nil
      finish_fade
      @spares.clear
      @decoders.clear
      @files.each(&.close)
      @files.clear
    end
  end
end
