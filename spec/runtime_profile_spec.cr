require "spec"
require "../src/garnet-audio/plugin"

{% if flag?(:garnet_profile) %}
  private def audio_counters(session, frame)
    result = {} of String => Float64
    session.counters.each do |counter|
      next unless counter.frame == frame
      name = session.name(counter.name)
      next unless name.starts_with?("audio.")
      result.has_key?(name).should be_false
      result[name] = counter.value
    end
    result
  end

  describe "game audio profiles" do
    it "attributes scheduled, playing, short and skipped cues to their original emitter" do
      world = Garnet::World.new
      world.add_plugin(Garnet::Audio::Plugin.new(device: false))
      recorder = Garnet::Profile::Recorder.new(window: 8)
      recorder.attach(world)
      output = world.resource(Garnet::Audio::Output)
      bell = world.spawn(Garnet::Name.new("Bell"))
      handle = bell.handle
      sound = Garnet::Audio::Sound.new(Slice(Float32).new(960, 0.2_f32))
      delayed = output.play(sound, delay: 0.01, gain: 0.4, pan: -0.25)
      short = output.play(sound)
      skipped = output.play_at(sound, Garnet::Audio::Position.new(1000, 0, 0))
      [delayed, short, skipped].each { |cue| output.profile_emitter(cue, bell) }
      world.destroy(bell)
      world.spawn(Garnet::Name.new("Ship"))
      [0.005_f32, 0.006_f32, 0.02_f32].each do |dt|
        start = Time.instant
        world.frame(dt)
        recorder.end_frame(world, start)
      end
      session = recorder.session
      session.audio_voices.each do |row|
        row.entity.should eq(handle)
        session.name(row.name || raise "missing emitter").should eq("Bell")
      end
      rows = session.audio_voices.select { |row| row.cue == delayed.id }
      rows.map(&.state.to_s).should eq(["Scheduled", "Playing", "Finished"])
      rows.map(&.voice).uniq.size.should eq(1)
      rows.first.voice.should_not be_nil
      rows.first.gain.should eq(0.4_f32)
      rows.first.pan.should eq(-0.25_f32)
      rows.first.kind.clip?.should be_true
      rejected = session.audio_voices.find! { |row| row.cue == skipped.id }
      rejected.state.skipped?.should be_true
      rejected.voice.should be_nil
      completed = session.audio_voices.select { |row| row.cue == short.id }
      completed.map(&.state.to_s).should eq(["Playing", "Finished"])
      completed.last.voice.should eq(completed.first.voice)
    ensure
      world.try &.close
    end

    it "preserves the terminal voice when playback fits inside one block" do
      world = Garnet::World.new
      world.add_plugin(Garnet::Audio::Plugin.new(device: false))
      recorder = Garnet::Profile::Recorder.new(window: 2)
      recorder.attach(world)
      output = world.resource(Garnet::Audio::Output)
      cue = output.play(Garnet::Audio::Sound.new(Slice[0.1_f32, 0.1_f32]))
      output.profile_emitter(cue, world.spawn(Garnet::Name.new("Tap")))
      start = Time.instant
      world.frame(0.01_f32)
      recorder.end_frame(world, start)
      session = recorder.session
      session.audio_voices.size.should eq(1)
      row = session.audio_voices.first
      row.state.finished?.should be_true
      row.cue.should eq(cue.id)
      row.voice.should_not be_nil
      session.name(row.name || raise "no emitter").should eq("Tap")
    ensure
      world.try &.close
    end

    it "round trips distinct PCM storage, scheduled voices and per-frame work through a profile session" do
      world = Garnet::World.new
      world.add_plugin(Garnet::Audio::Plugin.new(device: false))
      recorder = Garnet::Profile::Recorder.new(window: 8)
      recorder.attach(world)
      output = world.resource(Garnet::Audio::Output)
      sound = Garnet::Audio::Sound.new(Slice(Float32).new(960, 0.2_f32))
      output.play(sound)
      delayed = output.play(sound, delay: 1.second)
      output.play_at(sound, Garnet::Audio::Position.new(1000, 0, 0))
      [0.005_f32, 0_f32, 0.01_f32].each do |dt|
        start = Time.instant
        world.frame(dt)
        recorder.end_frame(world, start)
      end
      output.stop(delayed)
      world.frame(0_f32)
      recorder.end_frame(world, Time.instant)
      io = IO::Memory.new
      recorder.session.write(io)
      io.rewind
      session = Garnet::Profile::Session.read(io)
      first = audio_counters(session, 0)
      first["audio.voices"].should eq(2)
      first["audio.scheduled"].should eq(1)
      first["audio.clip_bytes"].should eq(3840)
      first["audio.render_frames"].should eq(240)
      first["audio.render_ms"].should be > 0
      first["audio.render_load_pct"].should be_close(first["audio.render_ms"] * 20, 0.0001)
      first["audio.master_peak"].should be_close(0.2, 0.001)
      first["audio.effects_peak"].should be_close(0.2, 0.001)
      first["audio.music_peak"].should eq(0)
      first["audio.skipped"].should eq(1)
      first.has_key?("audio.underrun_frames").should be_false
      idle = audio_counters(session, 1)
      idle["audio.render_ms"].should eq(0)
      idle["audio.render_frames"].should eq(0)
      idle.has_key?("audio.master_peak").should be_false
      idle.has_key?("audio.render_load_pct").should be_false
      idle["audio.skipped"].should eq(0)
      audio_counters(session, 2)["audio.voices"].should eq(1)
      audio_counters(session, 3)["audio.clip_bytes"].should eq(0)
    ensure
      world.try &.close
    end

    it "collects worker totals exactly once and resets the baseline on a backend switch" do
      world = Garnet::World.new
      plugin = Garnet::Audio::Plugin.new(device: true)
      world.add_plugin(plugin)
      output = world.resource(Garnet::Audio::Output)
      recorder = Garnet::Profile::Recorder.new(window: 8)
      recorder.attach(world)
      sound = Garnet::Audio::Sound.new(Slice(Float32).new(960, 0_f32))
      loop_cue = output.play(sound, loop_frames: {0, 480})
      output.profile_emitter(loop_cue, world.spawn(Garnet::Name.new("Surf")))
      start = Time.instant
      world.frame(0_f32)
      recorder.end_frame(world, start)
      # Allow several mixer pumps before collecting again. A machine
      # without a device uses the same worker with a scratch buffer.
      deadline = Time.instant + 4.seconds
      loop do
        sleep 30.milliseconds
        start = Time.instant
        world.frame(0_f32)
        recorder.end_frame(world, start)
        break if output.sample_clock > 0 && audio_counters(recorder.session, recorder.frame_index - 1)["audio.voices"] == 1
        raise "Mixer did not publish its voice" if Time.instant > deadline
      end
      sample = recorder.session.audio_voices.last
      sample.cue.should eq(loop_cue.id)
      sample.kind.clip?.should be_true
      recorder.session.name(sample.name || raise "no emitter").should eq("Surf")
      clock = output.sample_clock
      start = Time.instant
      world.frame(0_f32)
      recorder.end_frame(world, start)
      counters = audio_counters(recorder.session, recorder.frame_index - 1)
      counters["audio.render_frames"].should eq(output.sample_clock - clock)
      counters.has_key?("audio.underrun_frames").should eq(!output.stats.nil?)
      plugin.use_headless!
      start = Time.instant
      world.frame(0.005_f32)
      recorder.end_frame(world, start)
      switched = audio_counters(recorder.session, recorder.frame_index - 1)
      switched["audio.render_frames"].should eq(240)
      switched["audio.voices"].should eq(0)
      recorder.session.audio_voices.any? { |row| row.frame == recorder.frame_index - 1 }.should be_false
      switched.has_key?("audio.underrun_frames").should be_false
    ensure
      world.try &.close
    end

    it "includes reads of streams ending within a frame and releases their buffers" do
      file = File.tempfile(".wav")
      file.close
      recording = Garnet::Audio::Recording.new(48000, 2)
      recording.append(Slice(Float32).new(960, 0.1_f32))
      recording.write_wav(file.path)
      world = Garnet::World.new
      recorder = Garnet::Profile::Recorder.new(window: 8)
      recorder.attach(world)
      world.add_plugin(Garnet::Audio::Plugin.new(device: false))
      output = world.resource(Garnet::Audio::Output)
      output.stream(file.path)
      2.times do |index|
        output.stream(file.path) if index == 1
        start = Time.instant
        world.frame(index == 0 ? 0.005_f32 : 0.02_f32)
        recorder.end_frame(world, start)
      end
      first = audio_counters(recorder.session, 0)
      first["audio.streams"].should eq(1)
      first["audio.stream_buffer_bytes"].should be > 0
      first["audio.stream_read_frames"].should eq(480)
      last = audio_counters(recorder.session, 1)
      last["audio.streams"].should eq(0)
      last["audio.stream_buffer_bytes"].should eq(0)
      last["audio.stream_read_frames"].should eq(480)
      last["audio.stream_read_ms"].should be > 0
      last["audio.stream_read_ms"].should be <= last["audio.render_ms"]
    ensure
      world.try &.close
      file.try &.delete
    end
  end
{% end %}

{% if flag?(:garnet_profile) %}
  it "records virtual clips separately from scheduled clips and follows the same cue on promotion" do
    world = Garnet::World.new
    config = Garnet::Audio::MixerConfig.new(max_real_clips: 1)
    world.add_plugin(Garnet::Audio::Plugin.new(device: false, mixer_config: config))
    recorder = Garnet::Profile::Recorder.new(window: 4)
    recorder.attach(world)
    output = world.resource(Garnet::Audio::Output)
    sound = Garnet::Audio::Sound.new(Slice(Float32).new(960, 0.5_f32))
    surf = output.play(sound, :ambience, loop_frames: {0, 480})
    output.profile_emitter(surf, world.spawn(Garnet::Name.new("Surf")))
    blocker = output.play(sound, :dialogue, priority: 2)
    output.play(sound, delay: 1.second, priority: 3)
    2.times do |i|
      output.stop(blocker) if i == 1
      start = Time.instant
      world.frame(0.002_f32)
      recorder.end_frame(world, start)
    end
    session = recorder.session
    rows = session.audio_voices.select { |row| row.cue == surf.id }
    rows.map(&.state.to_s).should eq(["Virtual", "Playing"])
    rows.map(&.voice).uniq.size.should eq(1)
    rows.map { |row| session.name(row.name || raise "missing name") }.uniq.should eq(["Surf"])
    audio_counters(session, 0)["audio.virtual_clips"].should eq(1)
    audio_counters(session, 0)["audio.scheduled"].should eq(1)
    audio_counters(session, 1)["audio.virtual_clips"].should eq(0)
  ensure
    world.try &.close
  end
{% end %}

{% if flag?(:garnet_profile) %}
  describe Garnet::Audio::Mixer do
    it "exposes the same Kino snapshot used to attribute a scheduled voice to its cue" do
      mix = Garnet::Audio::Mixer.new
      clip = Garnet::Audio::Sound.new(Slice(Float32).new(32, 0.1_f32))
      voice = mix.play(clip, at: 10_u64)
      cue = Garnet::Audio::Cue.new(17_u64)
      rows = [] of Garnet::Audio::VoiceReading
      mix.capture_voices(rows, {voice => cue})
      snapshot = mix.profile_snapshot
      snapshot.should be_a(Kino::Mixer::Session::ProfileSnapshot)
      snapshot.scheduled.should eq(1)
      rows.first.cue.should eq(cue)
      rows.first.state.scheduled?.should be_true
      mix.render(Slice(Float32).new(22))
      mix.capture_voices(rows, {voice => cue})
      rows.size.should eq(1)
      rows.first.state.playing?.should be_true
      rows.first.voice.should eq(voice)
      mix.profile_snapshot.scheduled.should eq(0)
    ensure
      mix.try(&.close)
    end
  end
{% end %}
