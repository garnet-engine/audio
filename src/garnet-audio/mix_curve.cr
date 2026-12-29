require "json"

module Garnet::Audio
  # Cubic Bézier from (0,0) to (1,1) with fixed handle times at 1/3
  # and 2/3. Time stays linear, so evaluation needs no solver or table.
  # A partial influence leaves part of the caller's easing intact.
  class MixCurve
    getter early : Float64, late : Float64, influence : Float64

    def initialize(@early : Float64, @late : Float64, @influence = 1.0)
      unless (0.0..1.0).includes?(early) && (0.0..1.0).includes?(late) && (0.0..1.0).includes?(influence)
        raise ArgumentError.new("Mix curve handles and influence must be in 0..1")
      end
    end

    def_equals_and_hash early, late, influence

    def apply(progress : Float64, fallback : Float64 = progress.clamp(0.0, 1.0)) : Float64
      t = progress.clamp(0.0, 1.0)
      u = 1.0 - t
      shaped = t * (3.0 * u * (u * early + t * late) + t * t)
      return shaped if influence == 1.0
      fallback + (shaped - fallback) * influence
    end

    def to_json_any : JSON::Any
      data = JSON.parse({early: early, late: late}.to_json)
      data.as_h["influence"] = JSON::Any.new(influence) unless influence == 1.0
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise ArgumentError.new("Expected a mix curve object")
      new(number(obj["early"]?), number(obj["late"]?), obj.has_key?("influence") ? number(obj["influence"]) : 1.0)
    end

    private def self.number(value)
      value.try(&.as_f?) || value.try(&.as_i64?).try(&.to_f64) || raise ArgumentError.new("Expected a numeric mix curve value")
    end
  end
end
