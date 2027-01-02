require "./sound_patch"
require "./patch_preset"
require "./patch_probe"
require "./patch_stream"

module Garnet::Audio
  # Thin `SoundSource` adapter over `MelodyBay::PatchSource`, converting
  # `Garnet::Audio::Sound` clip maps and file-path stream maps into
  # `MelodyBay::AudioBuffer` and `MelodyBay::PatchStream`, and translating
  # `MelodyBay::Error` into `Garnet::Audio::Error`.
  class PatchSource < SoundSource
    MAX_HITS = MelodyBay::PatchSource::MAX_HITS

    # Melody Bay opens the per-node buffers together and can release them
    # inside the very first render. Preserve the measurement, never the buffers.
    private class Voice < MelodyBay::PatchSource
      @released_bytes = 0_i64

      def peak_stream_buffer_bytes : Int64
        {@released_bytes, stream_buffer_bytes}.max
      end

      def close : Nil
        @released_bytes = peak_stream_buffer_bytes
        super
      end
    end

    @inner : Voice

    # Inspectors draw the same envelope curve that the renderer samples.
    def self.adsr_level(start : Float64, target : Float64, fraction : Float64, curve : Float64)
      MelodyBay::PatchSource.adsr_level(start, target, fraction, curve)
    end

    def initialize(patch : SoundPatch, clips : Hash(String, Sound) = {} of String => Sound,
                   *, streams = {} of String => String,
                   preset : (String | PatchPreset)? = nil)
      buffers = clips.transform_values { |sound| MelodyBay::AudioBuffer.from_sound(sound) }
      patch_streams = {} of String => MelodyBay::PatchStream
      streams.each do |name, entry|
        patch_streams[name] = case entry
                              when MelodyBay::PatchStream then entry
                              when String                 then FilePatchStream.new(entry)
                              else                             FilePatchStream.new(entry.path)
                              end
      end
      @inner = begin
        Voice.new(patch, buffers, streams: patch_streams, preset: preset)
      rescue ex : MelodyBay::Error
        raise Error.new(ex.message)
      end
    end

    def frame : Int64
      @inner.frame
    end

    def patch : SoundPatch
      @inner.patch
    end

    def finished? : Bool
      @inner.finished?
    end

    def parameter(name : String, value : Number, frames : Int32 = 0) : Nil
      @inner.parameter(name, value, frames)
    end

    def trigger(name : String, *, at_frame : Int64? = nil) : Nil
      @inner.trigger(name, at_frame: at_frame)
    end

    def trigger_state
      @inner.trigger_state
    end

    def trigger_state(name : String)
      @inner.trigger_state(name)
    end

    def probe : PatchProbe?
      @inner.probe
    end

    def reference_probe : PatchProbe?
      @inner.reference_probe
    end

    def probe(name : String, *, capacity : Int32 = 4096, reference : String? = nil) : PatchProbe
      @inner.probe(name, capacity: capacity, reference: reference)
    end

    def clear_probe : Nil
      @inner.clear_probe
    end

    def stream_count : Int32
      @inner.stream_count
    end

    def stream_buffer_bytes : Int64
      @inner.stream_buffer_bytes
    end

    def peak_stream_buffer_bytes : Int64
      @inner.peak_stream_buffer_bytes
    end

    def close : Nil
      @inner.close
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      Audio.check_rate(sample_rate)
      @inner.render(output, sample_rate)
    rescue ex : MelodyBay::Error
      raise Error.new(ex.message)
    end
  end
end
