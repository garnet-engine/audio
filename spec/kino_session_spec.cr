require "spec"
require "../src/garnet-audio"

describe Garnet::Audio::Mixer do
  it "renders the same routed audio from a Garnet asset and a Kino stream" do
    encoded = Kino::Audio.encode(Kino::Audio::Format::WAV, Slice[0.5_f32, 0.25_f32, -0.5_f32], sample_rate: 48_000, channels: 1)
    config = Garnet::Audio::MixerConfig.new(buses: [Garnet::Audio::BusConfig.new("fx", gain: 0.5_f32)])
    loaded = Garnet::Audio::MixerConfig.load(Garnet::Content::MemorySource.new(config.to_json.to_slice))
    mixer = Garnet::Audio::Mixer.new
    session = Kino::Audio::Session.new
    route = loaded.apply_to(mixer)
    buses = Kino::Mixer::Session::MixerConfig.from_json(config.to_json).apply_to(session)
    mixer.play_stream(Garnet::Content::MemorySource.new(encoded), route["fx"], at: 2_u64)
    session.play_stream(encoded, buses["fx"], at: 2_u64)
    expected = Slice(Float32).new(16)
    actual = Slice(Float32).new(16)
    session.render(expected)
    mixer.render(actual)
    actual.should eq(expected)
    actual[4].should be_close(0.25, 0.0001)
    mixer.drain_events.map(&.sample_frame).should eq(session.drain_events.map(&.sample_frame))
    expect_raises(Garnet::Audio::Error) { mixer.gain(buses["fx"]) }
    mixer.close
    session.close
  end
end
