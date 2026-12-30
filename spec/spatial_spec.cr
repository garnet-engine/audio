require "spec"
require "../src/garnet-audio"

describe Garnet::Audio::SpatialMixer do
  it "uses height and listener orientation even without a scene" do
    # The source lives outside a scene.
    mixer = Garnet::Audio::Mixer.new
    spatial = Garnet::Audio::SpatialMixer.new(mixer)
    origin = Garnet::Audio::Position.new(0, 0, 0)
    sound = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
    spatial.listeners = [Garnet::Audio::Listener.new(origin, Garnet::Audio::Position.new(1, 0, 0))]
    spatial.play(sound, position: Garnet::Audio::Position.new(2, 0, 0), range: 4.0).should_not be_nil
    spatial.play(sound, position: Garnet::Audio::Position.new(0, 0, 5), range: 4.0).should be_nil
    result = Slice(Float32).new(2)
    mixer.render(result)
    result[0].should be < result[1]
    result[1].should be_close(0.25_f32, 0.001)
  end
end

describe "Garnet::Audio vectors and numbers" do
  it "accepts Vec3 positions and Number arguments" do
    mixer = Garnet::Audio::Mixer.new
    spatial = Garnet::Audio::SpatialMixer.new(mixer)
    sound = Garnet::Audio::Sound.new(Slice[1_f32, 1_f32])
    listener = Garnet::Audio::Listener.new(Garnet::Math::Vec3.zero, Garnet::Math::Vec3.new(1, 0, 0))
    spatial.listeners = [listener]
    listener.mix_at(Garnet::Math::Vec3.new(2, 0, 0), 4).should eq(listener.mix_at(Garnet::Audio::Position.new(2, 0, 0), 4.0))
    voice = spatial.play(sound, position: Garnet::Math::Vec3.new(2, 0, 0), range: 4, gain: 1)
    voice.should_not be_nil
    mixer.gain(voice.not_nil!, 0.5)
    mixer.pan(voice.not_nil!, 0)
    Garnet::Audio::Position.new(Garnet::Math::Vec3.new(1, 2, 3)).to_vec3.should eq(Garnet::Math::Vec3.new(1, 2, 3))
    Garnet::Audio::SpatialCue.new(sound, Garnet::Math::Vec3.zero, delay: 250.milliseconds).delay.should eq(0.25)
  end
end

private alias A = Garnet::Audio

describe A::Falloff do
  it "keeps squared attenuation by default and normalizes the curve outside the inner radius" do
    A::Falloff.new.gain(0.5).should eq(0.25)
    curve = A::MixCurve.new(0.0, 1.0)
    profile = A::Falloff.new(0.5, curve)
    profile.gain(0.0).should eq(1)
    profile.gain(0.5).should eq(1)
    profile.gain(0.625).should eq(0.84375)
    profile.gain(0.75).should eq(0.5)
    profile.gain(1.0).should eq(0)
    profile.gain(2.0).should eq(0)
    blended = A::Falloff.new(0.5, A::MixCurve.new(0.0, 1.0, 0.5))
    blended.gain(0.75).should eq(0.375)
    {A::Falloff.new, profile, blended}.each do |value|
      A::Falloff.from_json(value.to_json_any.to_json).should eq(value)
    end
  end

  it "rejects malformed profiles before placement" do
    [-0.1, 1.0, Float64::NAN, Float64::INFINITY].each do |inner|
      expect_raises(ArgumentError) { A::Falloff.new(inner) }
    end
    base = A::Falloff.new.to_json_any
    {"version" => "2", "format" => "false", "inner" => %("1"), "curve" => %({"early":1.2,"late":0})}.each do |key, value|
      invalid = base.as_h.dup
      invalid[key] = JSON.parse(value)
      expect_raises(ArgumentError) { A::Falloff.from_json(invalid.to_json) }
    end
  end

  it "weights pan by each listener's curved gain and uses the loudest level" do
    axis = A::Position.new(1, 0, 0)
    listeners = [A::Listener.new(A::Position.new(-2, 0, 0), axis), A::Listener.new(A::Position.new(6, 0, 0), axis)]
    level, pan = A.mix_at(listeners, A::Position.new(0, 0, 0), 8, A::Falloff.new(0.5))
    level.should eq(1)
    pan.should be_close(0.88 * 0.75 / 1.25, 0.00001)
  end

  it "applies profiles to single, moving and batched sounds" do
    mixer = A::Mixer.new
    spatial = A::SpatialMixer.new(mixer)
    spatial.listeners = [A::Listener.new(A::Position.new(0, 0, 0), A::Position.new(1, 0, 0))]
    sound = A::Sound.new(Slice(Float32).new(4, 1_f32))
    profile = A::Falloff.new(0.5)
    point = A::Position.new(0, 6, 0)
    samples = Slice(Float32).new(2)
    voice = spatial.play(sound, position: point, range: 8, falloff: profile).not_nil!
    mixer.render(samples)
    samples[0].should eq(0.25)
    spatial.place(voice, position: point, range: 12, falloff: profile)
    mixer.render(samples)
    samples[0].should eq(1)
    spatial.play([A::SpatialCue.new(sound, point, 8, falloff: profile)])
    mixer.render(samples)
    samples[0].should eq(0.25)
    mixer.close
  end
end
