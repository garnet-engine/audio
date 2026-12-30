require "spec"
require "../src/garnet-audio/plugin"

private def tone(frames = 480)
  Garnet::Audio::Sound.new(Slice(Float32).new(frames * 2, 0.1_f32))
end

describe Garnet::Audio::Plugin do
  it "starts and retunes a pitched stream through queued output commands" do
    file = File.tempfile(".wav")
    file.close
    recording = Garnet::Audio::Recording.new(48000, 1)
    recording.append(Slice[0.25_f32, 0.5_f32, 0.75_f32, 1_f32])
    recording.write_wav(file.path, bits: 32)
    game = Garnet::Audio::Headless.new
    expect_raises(ArgumentError) { game.output.stream(file.path, pitch: 0) }
    cue = game.output.stream(file.path, pitch: 0.5)
    game.render(2).should eq(Slice[0.25_f32, 0.25_f32, 0.375_f32, 0.375_f32])
    game.output.pitch(cue, 2)
    game.render(2).should eq(Slice[0.5_f32, 0.5_f32, 1_f32, 1_f32])
    game.events.should eq([Garnet::Audio::CueFinished.new(cue, :finished)])
  ensure
    game.try(&.close)
    file.try(&.delete)
  end

  it "streams only the selected region on the game output" do
    file = File.tempfile(".wav")
    file.close
    recording = Garnet::Audio::Recording.new(48000, 2)
    recording.append(Slice[0.8_f32, 0.8_f32, 0.25_f32, -0.25_f32, 0.5_f32, 0.5_f32])
    recording.write_wav(file.path)
    game = Garnet::Audio::Headless.new
    cue = game.output.stream(file.path, region: Garnet::Audio::StreamRegion.new(1, 2))
    pcm = game.render(2)
    pcm[0].should be_close(0.25, 0.001)
    pcm[1].should be_close(-0.25, 0.001)
    pcm[2].should eq(0)
    game.events.should eq([Garnet::Audio::CueFinished.new(cue, :finished)])
  ensure
    game.try(&.close)
    file.try(&.delete)
  end

  it "mixes deterministically on the world thread without a device" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: false))
    output = world.resource(Garnet::Audio::Output)
    finished = [] of Garnet::Audio::CueFinished
    world.schedule.add(:post_update) { |w, _| w.events(Garnet::Audio::CueFinished) { |event| finished << event } }
    cue = output.play(tone(480))
    world.frame(0.005_f32)
    output.sample_clock.should eq(240)
    finished.should be_empty
    world.frame(0.005_f32)
    world.frame(0_f32)
    finished.map(&.cue).should eq([cue])
    finished.first.kind.finished?.should be_true
    world.close
  end

  it "stops cues and reports failures as events" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: false))
    output = world.resource(Garnet::Audio::Output)
    events = [] of Garnet::Audio::CueFinished
    world.schedule.add(:post_update) { |w, _| w.events(Garnet::Audio::CueFinished) { |event| events << event } }
    looping = output.play(tone, loop_frames: {0, 480})
    missing = output.stream("/nonexistent/garnet.wav")
    world.frame(0.01_f32)
    output.stop(looping)
    world.frame(0.01_f32)
    world.frame(0_f32)
    events.find { |event| event.cue == missing }.not_nil!.kind.failed?.should be_true
    events.find { |event| event.cue == looping }.not_nil!.kind.stopped?.should be_true
    expect_raises(ArgumentError) { output.play(tone, gain: 2_f32) }
    world.close
  end

  it "pauses mixing while the host is suspended" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: false))
    lifecycle = world.resource(Garnet::Lifecycle)
    output = world.resource(Garnet::Audio::Output)
    lifecycle.dispatch(:suspend)
    world.frame(0.01_f32)
    output.sample_clock.should eq(0)
    lifecycle.dispatch(:resume)
    world.frame(0.01_f32)
    output.sample_clock.should eq(480)
    world.close
  end

  it "mixes on its own thread independent of frames" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    output = world.resource(Garnet::Audio::Output)
    cue = output.play(tone(480))
    world.frame(0_f32)
    finished = false
    deadline = Time.instant + 3.seconds
    until finished || Time.instant > deadline
      sleep 20.milliseconds # no frames: the mixer thread keeps running
      world.frame(0_f32)
      world.events(Garnet::Audio::CueFinished) { |event| finished = true if event.cue == cue }
    end
    finished.should be_true
    output.sample_clock.should be > 480
    world.close
  end
  it "delivers a burst larger than the command queue to the mixer thread in order" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    output = world.resource(Garnet::Audio::Output)
    total = 3000 # nearly three times the queue capacity, in one frame
    ran = Atomic(Int32).new(0)
    out_of_order = Atomic(Int32).new(0)
    off_thread = Atomic(Int32).new(0)
    world_thread = Thread.current
    total.times do |index|
      output.send do |_|
        off_thread.add(1) unless Thread.current.same?(world_thread)
        out_of_order.add(1) unless ran.get == index
        ran.add(1)
      end
    end
    deadline = Time.instant + 3.seconds
    until ran.get == total || Time.instant > deadline
      world.frame(0_f32)
      sleep 2.milliseconds
    end
    ran.get.should eq(total)
    out_of_order.get.should eq(0)
    off_thread.get.should eq(total)
    world.close
  end

  it "reports mixer-thread failures back through the completion queue" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    output = world.resource(Garnet::Audio::Output)
    missing = output.stream("/nonexistent/garnet.wav")
    output.send { |_| raise "boom" }
    failed = nil
    errors = [] of String
    deadline = Time.instant + 3.seconds
    until (failed && errors.includes?("boom")) || Time.instant > deadline
      world.frame(0_f32)
      world.events(Garnet::Audio::CueFinished) { |event| failed = event if event.cue == missing }
      world.events(Garnet::Audio::OutputError) { |event| errors << event.message }
      sleep 2.milliseconds
    end
    failed.not_nil!.kind.failed?.should be_true
    errors.should contain("boom")
    world.close
  end

  it "records commands without allocating a closure per command" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: false))
    output = world.resource(Garnet::Audio::Output)
    cue = output.play(tone, loop_frames: {0, 480})
    20.times { 256.times { output.gain(cue, 0.5) }; world.frame(0.001_f32) }
    GC.collect
    before = GC.stats.total_bytes
    100.times { 256.times { output.gain(cue, 0.5) }; world.frame(0.001_f32) }
    # A Proc per command was about 32 bytes; plain values need none.
    ((GC.stats.total_bytes - before) / 25_600).should be < 4
    world.close
  end

  it "uses deterministic headless mixing when OfflineCapture is installed or switched via use_headless!" do
    world = Garnet::World.new
    world.add_resource(Garnet::Audio::OfflineCapture.new)
    plugin = world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    plugin.device?.should be_false
    headless = plugin.headless.not_nil!
    world.resource(Garnet::Audio::Output).play(tone(1600))
    world.frame(1_f32 / 60_f32)
    headless.last.size.should eq(1600)
    headless.last.any? { |sample| sample.abs > 0.05_f32 }.should be_true
    world.close

    # Also works when Audio::Plugin is added before switching to headless.
    world2 = Garnet::World.new
    plugin2 = world2.add_plugin(Garnet::Audio::Plugin.new(device: true))
    headless2 = plugin2.use_headless!.not_nil!
    plugin2.device?.should be_false
    world2.resource(Garnet::Audio::Output).play(tone(1600))
    world2.frame(1_f32 / 60_f32)
    headless2.last.size.should eq(1600)
    headless2.last.any? { |sample| sample.abs > 0.05_f32 }.should be_true
    world2.close
  end
end
