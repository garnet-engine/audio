require "json"

module Garnet::Audio
  # A directed state change. A division is 1 / count beats, while bar,
  # beat and loop grids span count whole units from the start of the song.
  record MusicTransition, from : String, to : String, grid : String = "bar",
    count : Int32 = 1, fade_beats : Float64 = 2.0, curve : String = "equal_power",
    accent : String? = nil, lead_beats : Float64 = 0.0, anchor : String? = nil do
    GRIDS  = %w[now division beat bar loop]
    CURVES = %w[equal_power linear]

    def validate(states, stem_names) : Nil
      {from, to}.each do |key|
        raise ArgumentError.new("Unknown transition state #{key}") unless key == "*" || states.has_key?(key)
      end
      raise ArgumentError.new("Unknown music grid #{grid}") unless GRIDS.includes?(grid)
      raise ArgumentError.new("Unknown fade curve #{curve}") unless CURVES.includes?(curve)
      raise ArgumentError.new("Transition count must be 1..1024") unless (1..1024).includes?(count)
      validate_times
      validate_anchor(stem_names)
    end

    private def validate_times
      raise ArgumentError.new("Choose an accent sound") if accent.try(&.blank?) || (lead_beats > 0 && !accent)
      unless fade_beats.finite? && fade_beats >= 0 && lead_beats.finite? && lead_beats >= 0
        raise ArgumentError.new("Fade and lead must be finite, nonnegative beat counts")
      end
    end

    private def validate_anchor(stem_names)
      if grid == "loop"
        raise ArgumentError.new("Select a loop anchor stem") unless stem_names.includes?(anchor)
      elsif anchor
        raise ArgumentError.new("Only loop transitions use an anchor")
      end
    end

    def to_json_any : JSON::Any
      data = JSON.parse({from: from, to: to, grid: grid, count: count, fade_beats: fade_beats, curve: curve, lead_beats: lead_beats}.to_json)
      data.as_h["accent"] = JSON::Any.new(accent) if accent
      data.as_h["anchor"] = JSON::Any.new(anchor) if anchor
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h
      new(obj["from"].as_s, obj["to"].as_s, obj["grid"]?.try(&.as_s) || "bar",
        obj["count"]?.try(&.as_i) || 1, beats(obj["fade_beats"]?, 2.0),
        obj["curve"]?.try(&.as_s) || "equal_power", obj["accent"]?.try(&.as_s),
        beats(obj["lead_beats"]?, 0.0), obj["anchor"]?.try(&.as_s))
    rescue KeyError | TypeCastError | OverflowError
      raise ArgumentError.new("Invalid music transition fields")
    end

    private def self.beats(value, default)
      value ? (value.as_f? || value.as_i64.to_f64) : default
    end
  end
end
