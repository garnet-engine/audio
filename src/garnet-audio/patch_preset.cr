module Garnet::Audio
  class SoundPatch
    # Keep stale Workshop variations from preventing ordinary patch playback.
    def preset_names : Array(String)
      @tree["render_presets"]?.try(&.as_h?.try(&.keys.sort!)) || [] of String
    end

    def preset(name : String, sample_rate : Int32 = SAMPLE_RATE) : PatchPreset
      data = @tree["render_presets"]?.try(&.as_h?.try(&.[name]?))
      raise ArgumentError.new("Unknown patch preset #{name}") unless data
      PatchPreset.from_json(self, data, sample_rate)
    end
  end

  # Compile only the requested variation, before the voice goes to the mixer.
  # A compiled preset can be shared by concurrent voices of the same patch.
  class PatchPreset
    MAX_KEYS   = 256
    MAX_FRAMES = 30 * 60 * SAMPLE_RATE
    private record Move, frame : Int32, name : String, value : Float64, ramp : Int32

    getter patch : SoundPatch
    getter sample_rate : Int32
    getter frames : Int32
    getter? stream_all : Bool
    @initial = {} of String => Float64
    @moves = [] of Move
    @hits = [] of Tuple(String, Int32)

    def self.from_json(patch : SoundPatch, data : JSON::Any, sample_rate : Int32 = SAMPLE_RATE)
      new(patch, data, sample_rate)
    rescue KeyError | TypeCastError | OverflowError
      raise ArgumentError.new("Invalid patch preset fields")
    end

    private def initialize(@patch : SoundPatch, data : JSON::Any, @sample_rate : Int32)
      Audio.check_rate(@sample_rate)
      length = data["frames"].as_i
      unless 1 <= length <= MAX_FRAMES && (@patch.duration.zero? || length <= (@patch.duration * SAMPLE_RATE).round)
        raise ArgumentError.new("Invalid patch preset duration")
      end
      @frames = {scale(length), 1}.max
      @stream_all = data["stream_all"].as_bool
      controls = @patch.program.select(&.live_parameter?).to_h { |node| {node.id, node.values} }
      data["parameters"].as_h.each do |name, value|
        @initial[name] = read_value(controls, name, value)
      end
      data["curves"].as_h.each do |name, keys|
        compile_curve(name, controls, keys.as_a, length)
      end
      @moves.sort_by!(&.frame)
      data["hits"].as_h.each do |name, hits|
        unless @patch.program.any? { |node| node.live_trigger? && node.id == name }
          raise ArgumentError.new("Missing live trigger #{name}")
        end
        times = hits.as_a
        validate_times(times, length, PatchSource::MAX_HITS) { |item| item.as_i }
        times.each { |item| @hits << {name, position(item.as_i)} }
      end
    end

    private def read_value(controls, name, item)
      range = controls[name]? || raise ArgumentError.new("Missing live parameter #{name}")
      value = item.as_f? || item.as_i64.to_f64
      unless value.finite? && range[1] <= value <= range[2]
        raise ArgumentError.new("Invalid preset value for #{name}")
      end
      value
    end

    private def validate_times(items, length, limit, &)
      raise ArgumentError.new("Expected 1 to #{limit} preset points") unless 1 <= items.size <= limit
      previous = -1
      items.each do |item|
        frame = yield item
        raise ArgumentError.new("Expected distinct increasing frames inside the preset") unless previous < frame < length
        previous = frame
      end
    end

    private def scale(frame)
      (frame.to_i64 * @sample_rate / SAMPLE_RATE).round.to_i
    end

    private def position(frame)
      {scale(frame), @frames - 1}.min
    end

    private def compile_curve(name, controls, keys, length)
      validate_times(keys, length, MAX_KEYS) { |key| key["frame"].as_i }
      previous = 0
      keys.each_with_index do |key, index|
        frame = position(key["frame"].as_i)
        value = read_value(controls, name, key["value"])
        step = key["step"].as_bool
        # The last key wins when downsampling collapses keys onto one frame.
        next if (following = keys[index + 1]?) && position(following["frame"].as_i) == frame
        if frame.zero?
          @initial[name] = value
          next
        end
        # A voice advances the ramp before the sample. Leave the previous
        # key's own sample intact and land on the destination exactly.
        ramp = step ? 0 : frame - previous
        @moves << Move.new(ramp.zero? ? frame : previous + 1, name, value, ramp)
        previous = frame
      end
    end

    def each_move(&)
      @initial.each { |name, value| yield 0, name, value, 0 }
      @moves.each { |move| yield move.frame, move.name, move.value, move.ramp }
    end

    def each_hit(&)
      @hits.each { |(name, frame)| yield name, frame }
    end
  end
end
