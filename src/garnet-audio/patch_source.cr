require "./sound_patch"
require "./patch_preset"
require "./patch_probe"
require "./patch_stream"

module Garnet::Audio
  class PatchSource < Kino::Audio::PatchSource
    protected def patch_error(ex : MelodyBay::Error) : Exception
      Error.new(ex.message)
    end
  end
end
