require "./dsp"

module Garnet::Audio
  alias FFT = Kino::DSP::FFT
  alias ConvolutionReverb = Kino::DSP::ConvolutionReverb
  alias HrtfPanner = Kino::DSP::HrtfPanner
  alias SpectrumAnalyzer = Kino::DSP::SpectrumAnalyzer
  alias LookaheadCompressor = Kino::DSP::LookaheadCompressor
  alias WaveShaperEffect = Kino::DSP::WaveShaper
end

class Kino::DSP::ConvolutionReverb
  # Builds a `ConvolutionReverb` from a `Garnet::Audio::Sound` impulse response.
  def self.from_sound(sound : Garnet::Audio::Sound, *, mix : Number = 0.5_f32, normalized : Bool = true) : self
    from_interleaved(sound.samples, 2, mix: mix, normalized: normalized)
  end
end
