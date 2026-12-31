require "spec"
require "../src/garnet-audio/plugin"

private def measured_gain(effect, frequency, rate)
  # Measure whole periods of the steady-state output after a warm-up block.
  block = Slice(Float32).new(rate // 5) do |index|
    Math.sin(2 * Math::PI * frequency * (index // 2) / rate).to_f32
  end
  energy = block.sum { |sample| sample.to_f64 ** 2 }
  effect.process(block.dup, rate)
  effect.process(block, rate)
  10 * Math.log10(block.sum { |sample| sample.to_f64 ** 2 } / energy)
end

describe Garnet::Audio::BiquadFilter do
  it "matches the measured gain of every mode at multiple render rates" do
    Garnet::Audio::BiquadFilter::Mode.each do |mode|
      filter = Garnet::Audio::BiquadFilter.new(mode, 1200.0, 1.5, 9.0)
      {44100, 48000}.each do |rate|
        {300, 1000, 5000}.each do |frequency|
          filter.reset
          filter.response_db(frequency, rate).should be_close(measured_gain(filter, frequency, rate), 0.001)
        end
      end
    end
  end

  it "handles endpoint zeros, nulls, reconfiguration and bypass" do
    filter = Garnet::Audio::BiquadFilter.new
    filter.response_db(0).should be_close(0, 0.0001)
    filter.response_db(24000).should eq(-150.0)
    filter.configure(mode: :notch)
    filter.response_db(1000).should eq(-150.0)
    filter.bypassed = true
    filter.response_db(1000).should eq(0.0)
    {-1, 24001, Float64::NAN, Float64::INFINITY}.each do |frequency|
      expect_raises(ArgumentError) { filter.response_db(frequency) }
    end
    expect_raises(ArgumentError) { filter.response_db(50, 0) }
  end

  it "preserves the stereo delay state across a query at another rate" do
    filter = Garnet::Audio::BiquadFilter.new
    reference = Garnet::Audio::BiquadFilter.new
    {filter, reference}.each(&.process(Slice[1_f32, -0.5_f32], 48000))
    filter.response_db(500, 44100)
    actual = Slice(Float32).new(32, 0_f32)
    expected = actual.dup
    filter.process(actual, 48000)
    reference.process(expected, 48000)
    actual.should eq(expected)
  end
end

describe Garnet::Audio::EQFilter do
  it "combines overlapping bands and follows bypass" do
    eq = Garnet::Audio::EQFilter.new(8.0, -6.0, 3.0, low_freq_hz: 400.0, mid_freq_hz: 600.0, high_freq_hz: 1500.0)
    eq.response_db(700).should be_close(measured_gain(eq, 700, 48000), 0.001)
    eq.bypassed = true
    eq.response_db(700).should eq(0.0)
    expect_raises(ArgumentError) { eq.response_db(-100) }
  end
end
