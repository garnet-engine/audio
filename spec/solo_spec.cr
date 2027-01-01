require "spec"
require "../src/garnet-audio"

private alias SoloAudio = Garnet::Audio

describe Garnet::Audio::Mixer do
  it "solos only routes through a shared return, including nested sends and pre-fader sources" do
    mixer = SoloAudio::Mixer.new
    room = mixer.bus(gain: 0.5)
    aux = mixer.bus
    dry = mixer.bus
    source = mixer.bus(dry, gain: 0.5)
    mixer.add_send(source, room, 0.5, pre_fader: true)
    mixer.add_send(source, aux, 0.25)
    mixer.add_send(room, aux, 0.5)
    tone = SoloAudio::Sound.new(Slice(Float32).new(64, 0.25_f32))
    [source, aux, dry, mixer.master].each { |bus| mixer.play(tone, bus) }
    block = Slice(Float32).new(8)

    mixer.solo([room])
    mixer.solo_path(source).should eq(:source)
    mixer.solo_path(room).should eq(:solo)
    mixer.solo_path(aux).should eq(:return)
    mixer.solo_path(dry).should eq(:excluded)
    mixer.render(block)
    # Only 1/16 through room plus its 1/32 post-fader send.
    block.to_a.should eq([0.09375_f32] * 8)
    mixer.meter(aux).peak_left.should eq(0.03125_f32)
    mixer.meter(dry).peak_left.should eq(0)
    mixer.solo([source])
    mixer.render(block)
    # Now include dry and both sends but no direct voices on their destinations.
    block[0].should eq(0.25_f32)
    mixer.solo([room, dry])
    mixer.render(block)
    block[0].should eq(0.46875_f32)
    mixer.solo([source, aux])
    mixer.solo_path(room).should eq(:through)
    mixer.render(block)
    block[0].should eq(0.5_f32)
    mixer.solo([mixer.master])
    mixer.render(block)
    block[0].should eq(1_f32)
    mixer.solo([] of SoloAudio::Bus)
    mixer.solo_path(room).should eq(:open)
    mixer.render(block)
    block[0].should eq(1_f32)
  ensure
    mixer.try(&.close)
  end

  it "keeps clocks and blocked send ramps moving across solo changes and routing edits" do
    mixer = SoloAudio::Mixer.new
    target = mixer.bus
    source = mixer.bus
    mixer.solo([target])
    mixer.solo_path(source).should eq(:excluded)
    voice = mixer.play(SoloAudio::Sound.new(Slice(Float32).new(12) { |i| (i // 2 + 1) / 16_f32 }), source)
    mixer.add_send(source, mixer.master, 0)
    mixer.set_send_gain(source, mixer.master, 1, SoloAudio::Tween.linear(2.0 / mixer.sample_rate))
    block = Slice(Float32).new(4)
    mixer.render(block)
    block.to_a.should eq([0_f32] * 4)
    mixer.sends(source).first.gain.should eq(1)
    mixer.add_send(source, target, 0.5)
    mixer.solo_path(source).should eq(:source)
    mixer.render(block)
    block[0].should eq(0.09375_f32)
    mixer.remove_send(source, target)
    mixer.solo_path(source).should eq(:excluded)
    mixer.solo([] of SoloAudio::Bus)
    mixer.render(block)
    block[0].should eq(0.625_f32)
    mixer.drain_events.should eq([SoloAudio::Completion.new(voice, :finished, 6_u64)])
  ensure
    mixer.try(&.close)
  end

  it "reserves clip slots for audible paths and validates every bus before changing the selection" do
    mixer = SoloAudio::Mixer.new(max_real_clips: 1)
    other = SoloAudio::Mixer.new
    room = mixer.bus
    silent = mixer.bus
    source = mixer.bus(gain: 0)
    mixer.add_send(silent, room, 0)
    mixer.add_send(source, room, 1, pre_fader: true)
    tone = SoloAudio::Sound.new(Slice(Float32).new(64, 0.25_f32))
    master = mixer.play(tone, mixer.master, priority: 10)
    bypass = mixer.play(tone, silent, priority: 5)
    audible = mixer.play(tone, source)
    mixer.solo([room])
    expect_raises(SoloAudio::Error) { mixer.solo([silent, other.master]) }
    mixer.solo_path(room).should eq(:solo)
    block = Slice(Float32).new(8)
    mixer.render(block)
    mixer.virtual?(master).should be_true
    mixer.virtual?(bypass).should be_true
    mixer.virtual?(audible).should be_false
    block[0].should eq(0.25_f32)
  ensure
    mixer.try(&.close)
    other.try(&.close)
  end

  it "suppresses the dry path and lets the return play its delayed signal" do
    mixer = SoloAudio::Mixer.new
    room = mixer.bus
    source = mixer.bus
    mixer.add_send(source, room, 0.5)
    mixer.add_effect(room, SoloAudio::DelayEffect.new(0.01, feedback: 0_f32, mix: 1_f32))
    mixer.play(SoloAudio::Sound.new(Slice[0.25_f32, -0.5_f32]), source)
    mixer.solo([room])
    block = Slice(Float32).new(960)
    mixer.render(block)
    block.all?(&.zero?).should be_true
    mixer.render(block)
    block[0].should eq(0.125_f32)
    block[1].should eq(-0.25_f32)
  ensure
    mixer.try(&.close)
  end

  it "keeps sidechain dependencies out of the audio routing mask" do
    mixer = SoloAudio::Mixer.new
    music = mixer.bus
    speech = mixer.bus
    mixer.set_duck(music, speech, SoloAudio::DuckConfig.new("speech", attack_ms: 0.0))
    mixer.solo([music])
    mixer.solo_path(speech).should eq(:excluded)
    tone = SoloAudio::Sound.new(Slice(Float32).new(64, 0.25_f32))
    mixer.play(tone, speech)
    mixer.play(tone, music)
    block = Slice(Float32).new(8)
    mixer.render(block)
    block[0].should eq(0.25_f32)
    mixer.duck_gain(music).should eq(1)
  ensure
    mixer.try(&.close)
  end
end
