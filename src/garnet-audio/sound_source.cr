module Garnet::Audio
  # Protocol for real-time procedural, synthesized, or streamed stereo audio
  # sources played directly inside `Mixer#play_source`.
  abstract class SoundSource
    # Renders up to `output.size // 2` interleaved stereo Float32 frames at *sample_rate*.
    # Returns number of stereo frames written (`0` indicates end of stream when `#finished?` is true).
    abstract def render(output : Slice(Float32), sample_rate : Int32) : Int32

    # Returns true once the source has no more frames to produce.
    abstract def finished? : Bool

    # Optional seek to *frame* (in output frames). Returns true if seeking is supported.
    def seek(frame : Int64) : Bool
      false
    end

    # Releases any resources held by this source when playback ends or stops.
    def close : Nil
    end
  end
end
