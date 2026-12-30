require "spec"
require "../src/garnet-audio/plugin"

private alias A = Garnet::Audio

private def tone(frames = 4800, level = 0.5_f32)
  A::Sound.new(Slice(Float32).new(frames * 2, level))
end

# Sum of absolute left and right samples in an interleaved block.
private def energy(block : Slice(Float32)) : {Float64, Float64}
  left = right = 0.0
  (block.size // 2).times do |frame|
    left += block[frame * 2].abs
    right += block[frame * 2 + 1].abs
  end
  {left, right}
end

# A listener at the origin hearing +X on the right.
private def listener(x = 0.0)
  A::Listener.new(A::Position.new(x, 0, 0), A::Position.new(1, 0, 0))
end

describe A::Headless do
  it "renders requested frames and reports completions" do
    headless = A::Headless.new
    cue = headless.output.play(tone(100))
    block = headless.render(64)
    block.size.should eq(128)
    block.all?(&.==(0.5_f32)).should be_true
    headless.output.sample_clock.should eq(64)
    headless.events.should be_empty
    headless.render(64)[72..].all?(&.zero?).should be_true
    headless.events.should eq([A::CueFinished.new(cue, :finished)])
    headless.last.size.should eq(128)
    headless.close
  end

  it "records every rendered block on request" do
    headless = A::Headless.new
    headless.recording = true
    headless.output.play(tone(10))
    headless.render(8)
    headless.render(4)
    headless.recorded.size.should eq(24)
    headless.recorded.count(&.==(0.5_f32)).should eq(20)
    headless.close
  end

  it "delays a cue on the sample clock" do
    headless = A::Headless.new
    headless.output.play(tone, delay: 10.0 / A::SAMPLE_RATE)
    block = headless.render(20)
    block[0, 20].all?(&.zero?).should be_true
    block[20, 20].all?(&.==(0.5_f32)).should be_true
    headless.close
  end
end

describe "Audio::Output spatial cues" do
  it "places cues relative to the listeners on the mixer side" do
    headless = A::Headless.new
    output = headless.output
    output.listeners = {listener}
    right = output.play_at(tone, A::Position.new(4, 0, 0), range: 8)
    left, right_level = energy(headless.render(32))
    right_level.should be > left * 2
    output.stop(right)
    headless.render(1)

    output.play_at(tone, Garnet::Math::Vec3.new(-4, 0, 0), range: 8)
    left, right_level = energy(headless.render(32))
    left.should be > right_level * 2
    headless.close
  end

  it "skips inaudible cues, cues over their voice limit and cues without listeners" do
    headless = A::Headless.new
    output = headless.output
    unheard = output.play_at(tone, A::Position.new(1, 0, 0))
    headless.render(4)
    headless.events.should eq([A::CueFinished.new(unheard, :skipped)])

    output.listeners = [listener]
    far = output.play_at(tone, A::Position.new(100, 0, 0), range: 10)
    first = output.play_at(tone, A::Position.new(1, 0, 0), voice_limit: 1)
    limited = output.play_at(tone, A::Position.new(1, 0, 0), voice_limit: 1)
    headless.render(4)
    headless.events.map { |event| event.as(A::CueFinished) }.map { |event| {event.cue, event.kind} }.should eq([{far, A::CompletionKind::Skipped}, {limited, A::CompletionKind::Skipped}])
    headless.engine.voice(first).should_not be_nil
    headless.close
  end

  it "re-places playing cues when listeners move, and moves cues with place" do
    headless = A::Headless.new
    output = headless.output
    output.listeners = {listener}
    hum = output.play_at(tone, A::Position.new(0, 0, 0), range: 10, loop: true)
    near = energy(headless.render(16)).sum
    near.should be > 0

    output.listeners = {listener(9.0)} # the listener walks away
    far = energy(headless.render(16)).sum
    far.should be < near / 10

    output.listeners = {listener(20.0)} # out of range: a loop keeps playing silently
    energy(headless.render(16)).sum.should eq(0)
    headless.engine.voice(hum).should_not be_nil

    output.place(hum, A::Position.new(20, 0, 0), range: 10) # the source follows
    energy(headless.render(16)).sum.should be_close(near, near * 0.01)
    headless.close
  end

  it "doesn't allocate a listener array per frame" do
    headless = A::Headless.new
    output = headless.output
    output.listeners = {listener}
    headless.render(1)
    stored = headless.engine.listeners
    output.listeners = {listener(1.0)}
    headless.render(1)
    headless.engine.listeners.same?(stored).should be_true
    headless.engine.listeners.first.position.x.should eq(1.0)
    headless.close
  end

  it "validates spatial arguments on the World thread" do
    output = A::Output.new
    expect_raises(ArgumentError) { output.play_at(tone, A::Position.new(Float64::NAN, 0, 0)) }
    expect_raises(ArgumentError) { output.play_at(tone, A::Position.new(0, 0, 0), range: 0) }
    expect_raises(ArgumentError) { output.play_at(tone, A::Position.new(0, 0, 0), voice_limit: 0) }
    expect_raises(ArgumentError) { output.play(tone, delay: -1) }
  end

  it "hands send blocks the engine with its channel buses" do
    headless = A::Headless.new
    output = headless.output
    output.play(tone, :effects)
    output.send do |engine|
      engine.gain(engine.bus(A::Channel::Effects), 0) # forwarded to the Mixer
    end
    headless.render(8).all?(&.zero?).should be_true
    output.send { |engine| engine.mixer.gain(engine.bus(A::Channel::Effects), 1) }
    headless.render(8).all?(&.==(0.5_f32)).should be_true
    headless.close
  end
end

describe A::Plugin do
  it "exposes the headless mixer of a device-less plugin" do
    world = Garnet::World.new
    plugin = A::Plugin.new(device: false)
    world.add_plugin(plugin)
    headless = plugin.headless.not_nil!
    headless.recording = true
    output = world.resource(A::Output)
    output.listeners = {listener}
    output.play_at(tone, A::Position.new(2, 0, 0))
    world.frame(0.005_f32)
    headless.last.size.should eq(480)
    headless.recorded.size.should eq(480)
    left, right = energy(headless.last)
    right.should be > left
    world.close
  end

  it "places cues on the mixer thread" do
    world = Garnet::World.new
    plugin = A::Plugin.new(device: true)
    world.add_plugin(plugin)
    plugin.headless.should be_nil
    output = world.resource(A::Output)
    errors = [] of String
    world.on_event(A::OutputError) { |event| errors << event.message }

    # Device discovery happens on the mixer thread before its first tick.
    # Wait for either real playback or the device-less clock to advance
    # before measuring delivery of a spatial cue.
    startup = Time.instant + 10.seconds
    while output.sample_clock.zero?
      world.frame(0.01_f32)
      break unless output.sample_clock.zero?
      fail "Mixer clock did not start. Audio errors: #{errors.inspect}" if Time.instant >= startup
      sleep 2.milliseconds
    end

    skipped = [] of A::CueFinished
    world.schedule.add(:post_update) { |w, _| w.events(A::CueFinished) { |event| skipped << event } }
    output.listeners = {listener}
    cue = output.play_at(tone, A::Position.new(500, 0, 0), range: 10)
    deadline = Time.instant + 2.seconds
    while skipped.empty? && Time.instant < deadline
      world.frame(0.01_f32)
      sleep 2.milliseconds
    end
    if skipped.empty?
      fail "Missing spatial cue completion at mixer frame #{output.sample_clock}. Audio errors: #{errors.inspect}"
    end
    skipped.should eq([A::CueFinished.new(cue, :skipped)])
  ensure
    world.try(&.close)
  end
end

describe "Audio::Output spatial profiles" do
  it "keeps a loop's falloff across listener and source moves and accepts live overrides" do
    headless = A::Headless.new
    output = headless.output
    output.listeners = {listener}
    profile = A::Falloff.new(0.5, A::MixCurve.new(0.0, 1.0))
    cue = output.play_at(tone, A::Position.new(6, 0, 0), range: 8, loop: true, falloff: profile)
    headless.render(8)[1].should eq(0.25)
    output.listeners = {listener(2.0)}
    headless.render(8)[1].should eq(0.5)
    output.place(cue, A::Position.new(8, 0, 0), range: 8)
    headless.render(8)[1].should eq(0.25)
    output.place(cue, A::Position.new(8, 0, 0), range: 8, falloff: A::Falloff.new)
    headless.render(8)[1].should eq(0.03125)
    headless.close
  end
end
