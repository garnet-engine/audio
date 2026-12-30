require "spec"
require "../src/garnet-audio/plugin"

private alias VA = Garnet::Audio

private def clip(values : Array(Float32))
  VA::Sound.new(Slice(Float32).new(values.size * 2) { |i| values[i // 2] })
end

private def left_samples(mixer, frames)
  output = Slice(Float32).new(frames * 2)
  mixer.render(output)
  Array.new(frames) { |i| output[i * 2] }
end

describe "Virtual clip voices" do
  it "preempts and promotes at exact sample offsets with the same result across buffer sizes" do
    [[6], [1, 2, 1, 2]].each do |sizes|
      mixer = VA::Mixer.new(max_real_clips: 1)
      bed = mixer.play(clip([0.1_f32, 0.2_f32, 0.3_f32]), loop_frames: {0, 3})
      alert = mixer.play(clip([0.7_f32, 0.8_f32]), at: 2_u64, priority: 5)
      sizes.flat_map { |size| left_samples(mixer, size) }.should eq([0.1_f32, 0.2_f32, 0.7_f32, 0.8_f32, 0.2_f32, 0.3_f32])
      mixer.virtual?(bed).should be_false
      mixer.drain_events.should eq([VA::Completion.new(alert, :finished, 4_u64)])
    end
  end

  it "preserves silent completion timing and counts virtual clips against the hard voice limit" do
    mixer = VA::Mixer.new(max_voices: 2, max_real_clips: 1)
    sound = clip([0.5_f32, 0.25_f32, 0.125_f32])
    mixer.play(sound, loop_frames: {0, 3})
    other = mixer.play(sound, pitch: 0.5, gain: 0.2)
    left_samples(mixer, 3).should eq([0.5_f32, 0.25_f32, 0.125_f32])
    mixer.virtual?(other).should be_true
    mixer.voice_available?.should be_false
    left_samples(mixer, 8)
    mixer.drain_events.should eq([VA::Completion.new(other, :finished, 6_u64)])
  end

  it "keeps the oldest tie, then follows spatial gain as the source moves" do
    config = VA::MixerConfig.new(max_real_clips: 1)
    headless = VA::Headless.new(VA::Output.new(mixer_config: config))
    origin = VA::Position.new(0, 0, 0)
    headless.output.listeners = [VA::Listener.new(origin, VA::Position.new(1, 0, 0))]
    near = headless.output.play_at(clip([0.4_f32]), origin, loop: true)
    far = headless.output.play_at(clip([0.8_f32]), origin, loop: true)
    headless.render(8).first.should eq(0.4_f32)
    headless.output.place(near, VA::Position.new(30, 0, 0))
    headless.render(8).first.should eq(0.8_f32)
    headless.output.place(near, origin)
    headless.output.stop(far)
    headless.render(8).first.should eq(0.4_f32)
    headless.events.should eq([VA::CueFinished.new(far, :stopped)])
  ensure
    headless.try(&.close)
  end
end

describe VA::MixerConfig do
  it "round-trips bus priority, honours per-cue overrides and leaves old mixers unlimited" do
    config = VA::MixerConfig.from_json(%({"version":1,"max_real_clips":1,"buses":[{"name":"dialogue","clip_priority":10}]}))
    headless = VA::Headless.new(VA::Output.new(mixer_config: config))
    sound = clip([0.5_f32])
    headless.output.play(sound, :ambience, loop_frames: {0, 1})
    headless.output.play(sound, :dialogue, gain: 0.25, loop_frames: {0, 1})
    headless.render(8).first.should eq(0.125_f32)
    headless.output.play(sound, :effects, gain: 0.5, priority: 11)
    headless.render(2).to_a.should eq([0.25_f32, 0.25_f32, 0.125_f32, 0.125_f32])
    headless.engine.mixer.max_real_clips = nil
    headless.engine.mixer.virtual_voice_count.should eq(0)
    headless.render(1).first.should eq(0.625_f32)
    VA::MixerConfig.from_json(%({"version":1})).max_real_clips.should be_nil
  ensure
    headless.try(&.close)
  end

  it "rejects bad budgets and malformed priorities" do
    [0, -1, 1.5, 4_294_967_296_i64].each do |value|
      expect_raises(ArgumentError) { VA::MixerConfig.from_json(%({"version":1,"max_real_clips":#{value}})) }
    end
    expect_raises(ArgumentError) { VA::MixerConfig.from_json(%({"version":1,"buses":[{"name":"fx","clip_priority":"high"}]})) }
    expect_raises(ArgumentError) { VA::Mixer.new(max_real_clips: 0) }
  end
end

describe "Virtual clip automation" do
  it "matches a continuously rendered loop after promotion with resampling, pitch and gain ramps" do
    sound = VA::Sound.new(Slice(Float32).new(80) { |i| i / 100_f32 }, 44100)
    [false, true].each do |automate_pitch|
      reference = VA::Mixer.new
      limited = VA::Mixer.new(max_real_clips: 1)
      [reference, limited].each do |mixer|
        voice = mixer.play(sound, loop_frames: {3, 37})
        mixer.ramp_voice_gain(voice, 0.25, duration_frames: 300_u64)
        mixer.set_pitch(voice, 2.5, VA::Tween.linear(0.02)) if automate_pitch
      end
      blocker = limited.play(clip([0.1_f32]), priority: 4, loop_frames: {0, 1})
      [63, 127, 32].each do |size|
        left_samples(reference, size)
        left_samples(limited, size)
      end
      limited.virtual_voice_count.should eq(1)
      limited.stop(blocker)
      left_samples(limited, 150).should eq(left_samples(reference, 150))
      limited.virtual_voice_count.should eq(0)
    end
  end

  it "lets another clip use silent frames even on a high priority automated voice" do
    mixer = VA::Mixer.new(max_real_clips: 1)
    mixer.play(clip([0.75_f32]), loop_frames: {0, 1})
    high = mixer.play(clip([0.25_f32]), priority: 1, loop_frames: {0, 1}, gain: 0)
    mixer.ramp_voice_gain(high, 1.0, start_frame: 2_u64)
    left_samples(mixer, 4).should eq([0.75_f32, 0.75_f32, 0.25_f32, 0.25_f32])
  end
end

describe "Clip budget routing" do
  it "reorders active clips on live bus edits, respecting silent ancestors and pre-fader sends" do
    mixer = VA::Mixer.new(max_real_clips: 1)
    parent = mixer.bus
    bus = mixer.bus(parent, 0.5_f32)
    mixer.play(clip([0.75_f32]), loop_frames: {0, 1})
    high = mixer.play(clip([0.5_f32]), bus, loop_frames: {0, 1})
    left_samples(mixer, 2).should eq([0.75_f32] * 2)
    mixer.clip_priority(bus, 1)
    left_samples(mixer, 2).should eq([0.25_f32] * 2)
    mixer.gain(parent, 0)
    left_samples(mixer, 2).should eq([0.75_f32] * 2)
    mixer.virtual?(high).should be_true
    mixer.gain(bus, 0)
    mixer.add_send(bus, mixer.master, 1_f32, pre_fader: true)
    left_samples(mixer, 2).should eq([0.5_f32] * 2)
  end
end
