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
