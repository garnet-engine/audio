require "json"
require "./sound_source"

module Garnet::Audio
  alias PatchPin = MelodyBay::PatchPin
  PATCH_ROUTE_STEPS = MelodyBay::PATCH_ROUTE_STEPS
  alias PatchOp = MelodyBay::PatchOp
  alias PatchClipRange = MelodyBay::PatchClipRange
  alias PatchNode = MelodyBay::PatchNode
  alias SoundPatch = MelodyBay::SoundPatch
end

class MelodyBay::SoundPatch
  def self.load(source : Garnet::Content::Source) : self
    from_json(source.open(&.gets_to_end))
  end
end
