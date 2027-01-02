require "spec"
require "../src/garnet-audio"

describe Garnet::Audio::Mixer do
  it "rejects a foreign LFO builder even when both engines allocated clock one" do
    first = Garnet::Audio::Mixer.new
    second = Garnet::Audio::Mixer.new
    speed = Garnet::Audio::ClockSpeed.beats_per_minute(120)
    builder = Garnet::Audio::LfoBuilder.new(clock: first.add_clock(speed))
    second.add_clock(speed)
    expect_raises(Garnet::Audio::Error, "Audio clock does not belong to this mixer") do
      second.add_lfo(builder)
    end
    first.add_lfo(builder)
  end

  it "keeps the master hard clip and clears meters on empty renders without advancing time" do
    mixer = Garnet::Audio::Mixer.new
    sound = Garnet::Audio::Sound.new(Slice[0.48_f32, -0.48_f32, 0.75_f32, -0.75_f32])
    2.times { mixer.play(sound) }
    output = Slice(Float32).new(4)
    mixer.render(output)
    output.should eq(Slice[0.96_f32, -0.96_f32, 1_f32, -1_f32])
    mixer.meter(mixer.master).peak_left.should eq(1.5_f32)
    mixer.render(Slice(Float32).empty)
    mixer.meter(mixer.master).peak_left.should eq(0_f32)
    mixer.sample_clock.should eq(2_u64)
  end
end
