require "./mix_curve"

module Garnet::Audio
  # Distance profile shared by the editor, World and mixer threads.
  # Distances are fractions of the emitter's range. The curve describes
  # remaining gain as proximity increases from the outer to the inner edge.
  struct Falloff
    FORMAT = "garnet-falloff-v1"

    getter inner : Float64, curve : MixCurve?

    def initialize(inner : Number = 0.0, @curve : MixCurve? = nil)
      @inner = inner.to_f64
      raise ArgumentError.new("Inner radius must be in [0, 1)") unless 0 <= @inner < 1
    end

    def gain(distance : Float64) : Float64
      return 1.0 if distance <= inner
      return 0.0 if distance >= 1.0
      proximity = (1.0 - distance) / (1.0 - inner)
      squared = proximity * proximity
      curve.try(&.apply(proximity, squared)) || squared
    end

    def to_json_any : JSON::Any
      data = JSON.parse({format: FORMAT, version: 1, inner: inner}.to_json)
      curve.try { |shape| data.as_h["curve"] = shape.to_json_any }
      data
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end

    def self.from_json(source : String | JSON::Any) : self
      node = source.is_a?(String) ? JSON.parse(source) : source
      obj = node.as_h? || raise ArgumentError.new("Expected a falloff object")
      unless obj["format"]?.try(&.as_s?) == FORMAT && obj["version"]?.try(&.as_i64?) == 1
        raise ArgumentError.new("Unsupported falloff format or version")
      end
      value = obj["inner"]?
      inner = value.try(&.as_f?) || value.try(&.as_i64?).try(&.to_f64) || raise ArgumentError.new("Expected a numeric inner radius")
      new(inner, obj["curve"]?.try { |shape| MixCurve.from_json_any(shape) })
    end
  end
end
