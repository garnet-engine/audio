require "./mix_curve"

module Garnet::Audio
  alias Falloff = Kino::Mixer::Falloff
end

struct Kino::Mixer::Falloff
  def self.new(inner : Number, curve : Kino::DSP::MixCurve) : self
    new(inner, Kino::Mixer::MixCurve.new(curve.early, curve.late, curve.influence))
  end

  def self.load(source : Garnet::Content::Source) : self
    from_json(source.open(&.gets_to_end))
  end
end
