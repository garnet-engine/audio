require "spec"
require "../src/garnet-audio/plugin"

module BankPatternSpec
  alias A = Garnet::Audio
  alias Pattern = A::BankPattern

  def self.sounds
    {"a" => A::Sound.new(Slice(Float32).new(480, 0.25_f32), 24000),
     "b" => A::Sound.new(Slice(Float32).new(640, 0.5_f32))}
  end

  def self.bank(pattern : Pattern? = nil, cooldown = 0.0)
    entries = [A::VariationEntry.new("a", pitch: 2_f32), A::VariationEntry.new("b")]
    A::SfxBank.new({"tap" => A::SfxGroup.new("tap", entries, mode: :sequence, pattern: pattern, cooldown_seconds: cooldown)})
  end

  def self.render(mixer, frames)
    pcm = Slice(Float32).new(frames * 2)
    mixer.render(pcm)
    pcm
  end

  def self.trial(size)
    mixer = A::Mixer.new
    pattern = Pattern.new(count: 25, delay: 0.025, interval: 0.05, jitter: 0.6, seed: 12_i64)
    group = bank(pattern).groups["tap"].copy_with(mode: A::SelectionMode::Random, pitch_jitter: 0.2_f32, gain_jitter: 0.1_f32)
    player = A::SfxBankPlayer.new(A::SfxBank.new({"tap" => group}), sounds, mixer)
    events = [] of A::BankAttempt
    run = player.start_pattern("tap", observer: ->(event : A::BankAttempt) { events << event; nil })
    output = Slice(Float32).new(200000)
    offset = 0
    while offset < output.size
      length = {size * 2, output.size - offset}.min
      mixer.render(output[offset, length])
      offset += length
    end
    run.attempts.should eq(25)
    events.first.frame.should eq(1200)
    run.repeating?.should be_false
    {output, events.map { |event| {event.frame, event.result.try(&.sound_id), event.result.try(&.pitch)} }}
  end

  describe Pattern do
    it "round trips intensity endpoints, interpolates and rejects invalid curves" do
      dynamics = A::BankDynamics.new(0.1, gain_from: 0.4, pitch_to: 1.5, curve: "ease_in")
      preset = Pattern.new(interval: 0.5, dynamics: dynamics)
      loaded = A::SfxBank.from_json(bank(preset).to_json).groups["tap"].pattern
      loaded.should eq(preset)
      point = preset.at(0.5)
      point.interval.should be_close(0.4, 1e-8)
      point.gain.should be_close(0.55, 1e-6)
      point.pitch.should eq(1.125)
      expect_raises(ArgumentError) { preset.at(Float64::NAN) }
      expect_raises(ArgumentError) { preset.copy_with(dynamics: dynamics.copy_with(interval: 0.0)).validate }
      expect_raises(ArgumentError) { preset.copy_with(dynamics: dynamics.copy_with(curve: "bad")).validate }
      expect_raises(ArgumentError) { preset.copy_with(dynamics: dynamics.copy_with(gain_to: -0.2)).validate }
    end

    it "preserves interval phase, reorders queued runs and keeps cue controls independent" do
      mixer = A::Mixer.new
      preset = Pattern.new(2, 0.4, dynamics: A::BankDynamics.new(0.1, pitch_to: 1.5, gain_to: 0.5))
      player = A::SfxBankPlayer.new(bank(preset), sounds, mixer)
      slow = player.start_pattern("tap", Pattern.new(2, 0.25))
      fast = player.start_pattern("tap")
      render(mixer, 4800)
      fast.intensity = 1.0
      fast.next_frame.should eq(8400)
      slow.next_frame.should eq(12000)
      render(mixer, 3600)
      fast.attempts.should eq(1)
      render(mixer, 1).first.should eq(0.125)
      fast.attempts.should eq(2)
      slow.attempts.should eq(1)
      render(mixer, 3600).last.should eq(0.5)
      expect_raises(ArgumentError) { fast.intensity = -1.0 }
    end

    it "keeps the jitter draw and remaining phase through repeated changes" do
      mixer = A::Mixer.new
      settings = Pattern.new(3, 0.4, jitter: 0.25, seed: 901_i64, dynamics: A::BankDynamics.new(0.1))
      player = A::SfxBankPlayer.new(bank(settings), sounds, mixer)
      run = player.start_pattern("tap")
      original = run.next_frame
      render(mixer, 1700)
      run.intensity = 1.0
      shorter = run.next_frame
      shorter.to_i.should be_close(1700 + (original - 1700) / 4, 1)
      run.intensity = 0.0
      run.next_frame.should eq(original)
      run.intensity = 1.0
      render(mixer, 500)
      run.intensity = 0.0
      run.next_frame.to_i.should be_close(original.to_i - 1500, 1)
    ensure
      mixer.try(&.close)
    end

    it "keeps a delayed start and the sounding clip intact when changing a gap" do
      mixer = A::Mixer.new
      preset = Pattern.new(3, 0.2, after_clip: true, delay: 0.1, dynamics: A::BankDynamics.new(0.0))
      player = A::SfxBankPlayer.new(bank(preset), sounds, mixer)
      run = player.start_pattern("tap", intensity: 1.0)
      run.intensity = 0.0
      run.next_frame.should eq(4800)
      render(mixer, 4900)
      run.intensity = 1.0
      run.next_frame.should eq(5040)
      render(mixer, 141).last.should eq(0.5)
      run.stop
      run.intensity = 0.0
      render(mixer, 12000)
      run.attempts.should eq(2)
    end

    it "applies gameplay intensity to the first voice and future triggers on a live cue" do
      game = A::Headless.new
      preset = Pattern.new(2, 0.4, dynamics: A::BankDynamics.new(0.1, gain_from: 0.5, pitch_to: 0.5))
      cue = game.output.play_pattern(bank(preset), sounds, "tap", intensity: 1.0)
      game.render(480).last.should eq(0.25)
      game.output.pattern_intensity(cue, 0.0)
      game.render(17280).max.should eq(0)
      game.render(320).first.should eq(0.25)
      game.events.should eq([A::CueFinished.new(cue, :finished)])
      expect_raises(ArgumentError) { game.output.pattern_intensity(cue, 1.1) }
    ensure
      game.try(&.close)
    end

    it "round trips group timing without making manual triggers repeat" do
      preset = Pattern.new(3, 0.5, 0.2, true, 123_i64, 0.1)
      loaded = A::SfxBank.from_json(bank(preset).to_json)
      loaded.groups["tap"].pattern.should eq(preset)
      mixer = A::Mixer.new
      player = A::SfxBankPlayer.new(loaded, sounds, mixer)
      player.trigger("tap")
      render(mixer, 100000)
      mixer.drain_events.size.should eq(1)
      A::SfxBank.from_json(bank.to_json).groups["tap"].pattern.should be_nil
      expect_raises(ArgumentError) { A::SfxBankPlayer.new(bank, sounds, mixer).start_pattern("tap") }
    end

    it "rejects malformed settings before changing playback" do
      [Pattern.new(-1), Pattern.new(interval: 0.0), Pattern.new(jitter: 1.0), Pattern.new(delay: -0.5)].each do |invalid|
        expect_raises(ArgumentError) { bank(invalid) }
      end
      expect_raises(ArgumentError) { Pattern.from_json_any(JSON.parse(%({"after_clip":1}))) }
      mixer = A::Mixer.new
      expect_raises(ArgumentError) { A::SfxBankPlayer.new(bank(Pattern.new), {"a" => sounds["a"]}, mixer).start_pattern("tap") }
      mixer.voice_count.should eq(0)
    end

    it "produces identical pitch, choices, frames and samples across block sizes" do
      small, trace = trial(127)
      large, other = trial(100000)
      trace.should eq(other)
      (small == large).should be_true
    end

    it "keeps gapless pitched clips running past voice capacity without consuming unrelated completions" do
      mixer = A::Mixer.new(max_voices: 2)
      manual = mixer.play(sounds["b"], gain: 0)
      player = A::SfxBankPlayer.new(bank(Pattern.new(count: 0, interval: 0.0, after_clip: true)), sounds, mixer)
      run = player.start_pattern("tap")
      pcm = render(mixer, 560 * 160)
      pcm[478].should eq(0.25)
      pcm[480].should eq(0.5)
      pcm[1120].should eq(0.25)
      pcm.min.should be > 0
      run.attempts.should eq(320)
      run.skipped.should eq(0)
      mixer.drain_events.map(&.voice).should eq([manual])
      mixer.close
      run.repeating?.should be_false
    end

    it "ends a resampled clip on its exact gapless boundary even with a single voice" do
      mixer = A::Mixer.new(max_voices: 1)
      clip = A::Sound.new(Slice(Float32).new(882, 0.25_f32), 44100)
      group = A::SfxGroup.new("tap", [A::VariationEntry.new("short")], max_voices: 1,
        pattern: Pattern.new(count: 3, interval: 0.0, after_clip: true))
      player = A::SfxBankPlayer.new(A::SfxBank.new({"tap" => group}), {"short" => clip}, mixer)
      run = player.start_pattern("tap")
      pcm = render(mixer, 1440)
      run.skipped.should eq(0)
      pcm.min.should eq(0.25)
      mixer.voice_count.should eq(0)
    end

    it "honors cooldowns at exact deadlines and preserves whole-block meters" do
      mixer = A::Mixer.new
      player = A::SfxBankPlayer.new(bank(Pattern.new(3, 0.05), cooldown: 0.2), sounds, mixer)
      run = player.start_pattern("tap")
      render(mixer, 4800)
      run.attempts.should eq(2)
      meter = mixer.meter(mixer.master)
      meter.peak_left.should eq(0.25)
      meter.rms_left.should be_close(0.25 * ::Math.sqrt(240.0 / 4800), 1e-6)
      render(mixer, 1)
      run.skipped.should eq(2)
      run.repeating?.should be_false
    end

    it "cancels one delayed pattern and lets a separate run ring out on request" do
      mixer = A::Mixer.new
      player = A::SfxBankPlayer.new(bank, sounds, mixer)
      cancelled = player.start_pattern("tap", Pattern.new(delay: 0.2))
      live = player.start_pattern("tap", Pattern.new(count: 0, interval: 0.05))
      cancelled.stop
      render(mixer, 2401).last.should eq(0.5)
      live.stop(tails: true)
      render(mixer, 12000).first.should eq(0.5)
      cancelled.attempts.should eq(0)
      live.attempts.should eq(2)
      mixer.voice_count.should eq(0)
    end

    it "switches entries from gameplay, detaches mutable inputs and reports a single completion" do
      game = A::Headless.new
      clips = sounds
      group = bank(Pattern.new(2, 0.05)).groups["tap"].copy_with(mode: A::SelectionMode::Switch,
        switch_parameter: "ground", switch_cases: {"grass" => 0, "rock" => 1})
      asset = A::SfxBank.new({"tap" => group})
      params = {"ground" => "grass"}
      cue = game.output.play_pattern(asset, clips, "tap", parameters: params)
      params["ground"] = "rock"
      clips.clear
      group.entries.clear
      game.render(2400).first.should eq(0.25)
      game.events.should be_empty
      game.output.pattern_parameter(cue, "ground", "rock")
      game.render(319).first.should eq(0.5)
      game.events.should be_empty
      game.render(1)
      game.events.should eq([A::CueFinished.new(cue, :finished)])
      game.events.should be_empty
    ensure
      game.try(&.close)
    end

    it "stops infinite playback from the world and leaves other cues alone" do
      game = A::Headless.new
      cue = game.output.play_pattern(bank(Pattern.new(count: 0)), sounds, "tap")
      game.render(10).first.should eq(0.25)
      game.output.stop(cue)
      other = game.output.play(sounds["b"])
      game.render(320).max.should eq(0.5)
      game.events.should eq([A::CueFinished.new(cue, :stopped), A::CueFinished.new(other, :finished)])
      game.render(24000).max.should eq(0)
    ensure
      game.try(&.close)
    end

    it "routes automatic playback to the effects channel via the game command queue" do
      game = A::Headless.new
      asset = bank(Pattern.new(2, 0.05))
      clips = sounds
      game.output.send do |engine|
        engine.mixer.gain(engine.bus(A::Channel::Effects), 0.5)
        engine.bank_player(asset, clips).start_pattern("tap")
      end
      pcm = game.render(2500)
      game.events.should be_empty
      pcm.first.should eq(0.125)
      pcm[4800].should eq(0.25)
    ensure
      game.try(&.close)
    end
  end
end

module BankPatternSpec
  def self.stream_file(frames = 480)
    file = File.tempfile(".wav")
    file.close
    recording = A::Recording.new(48_000, 2)
    recording.append(Slice(Float32).new(frames * 2, 0.25_f32))
    recording.write_wav(file.path, bits: 32)
    file
  end

  describe "Streamed variations" do
    it "matches a PCM bank across mixed gapless variations with a one-voice budget" do
      file = stream_file
      pattern = Pattern.new(count: 8, interval: 0.0, after_clip: true)
      group = bank(pattern).groups["tap"].copy_with(max_voices: 1)
      asset = A::SfxBank.new({"tap" => group})
      stream = A::MusicStream.measure(file.path)
      mixer = A::Mixer.new(max_voices: 1)
      player = A::SfxBankPlayer.new(asset, {"b" => sounds["b"]}, mixer, streams: {"a" => stream})
      events = [] of A::BankAttempt
      run = player.start_pattern("tap", observer: ->(event : A::BankAttempt) { events << event; nil })
      expected = A::Mixer.new(max_voices: 1)
      A::SfxBankPlayer.new(asset, sounds, expected).start_pattern("tap")
      {1, 239, 321, 68, 1611}.each do |frames|
        render(mixer, frames).should eq(render(expected, frames))
      end
      events.map(&.frame).should eq([0, 240, 560, 800, 1120, 1360, 1680, 1920])
      run.playing?.should be_false
      run.skipped.should eq(0)
      mixer.drain_events.should be_empty
    ensure
      mixer.try(&.close)
      expected.try(&.close)
      file.try(&.delete)
    end

    it "streams a long manual trigger without loading PCM and closes it on stop" do
      file = stream_file(A::SAMPLE_RATE * 60 + 1)
      mixer = A::Mixer.new
      player = A::SfxBankPlayer.new(bank, {} of String => A::Sound, mixer, streams: {"a" => A::MusicStream.new(file.path)})
      result = player.trigger("tap") || fail "Expected a streamed voice"
      result.pitch.should eq(2)
      render(mixer, 400).last.should eq(0.25_f32)
      {% if flag?(:garnet_profile) %}
        mixer.profile_snapshot.streams.should eq(1)
        mixer.profile_snapshot.clip_bytes.should eq(0)
        mixer.profile_snapshot.stream_buffer_bytes.should eq(4096 * 8)
      {% end %}
      mixer.stop(result.voice)
      mixer.drain_events.first.kind.stopped?.should be_true
    ensure
      mixer.try(&.close)
      file.try(&.delete)
    end

    it "rejects ambiguous clips and requires accurate measurements for after-clip timing" do
      file = stream_file
      asset = bank(Pattern.new(count: 3, interval: 0.0, after_clip: true))
      mixer = A::Mixer.new
      clips = {"b" => sounds["b"]}
      files = {"a" => A::MusicStream.new(file.path)}
      expect_raises(ArgumentError, "Multiple sources") { A::SfxBankPlayer.new(asset, sounds, mixer, streams: files).start_pattern("tap") }
      expect_raises(ArgumentError, "Measure stream") { A::SfxBankPlayer.new(asset, clips, mixer, streams: files).start_pattern("tap") }
      files["a"] = A::MusicStream.measure(file.path, 24000)
      expect_raises(ArgumentError, "mixer sample rate") { A::SfxBankPlayer.new(asset, clips, mixer, streams: files).start_pattern("tap") }
      mixer.voice_count.should eq(0)
    ensure
      mixer.try(&.close)
      file.try(&.delete)
    end

    it "rejects invalid stream paths before scheduling delayed triggers" do
      mixer = A::Mixer.new
      files = {"a" => A::MusicStream.new("bad\0path")}
      player = A::SfxBankPlayer.new(bank(Pattern.new(count: 2, delay: 0.1)), {"b" => sounds["b"]}, mixer, streams: files)
      expect_raises(ArgumentError, "Invalid streaming path") { player.start_pattern("tap") }
    ensure
      mixer.try(&.close)
    end

    it "detaches the queued stream table and finishes one game cue per pattern" do
      file = stream_file
      game = A::Headless.new
      files = {"a" => A::MusicStream.measure(file.path)}
      asset = bank(Pattern.new(count: 2, interval: 0.0, after_clip: true))
      cue = game.output.play_pattern(asset, {"b" => sounds["b"]}, "tap", streams: files)
      files.clear
      game.render(240).last.should eq(0.25_f32)
      game.events.should be_empty
      game.render(320).first.should eq(0.5_f32)
      game.events.should eq([A::CueFinished.new(cue, :finished)])
    ensure
      game.try(&.close)
      file.try(&.delete)
    end

    it "reports a file lost before a delayed trigger without disrupting unrelated audio" do
      game = A::Headless.new
      files = {"a" => A::MusicStream.new(File.tempname("missing-variation"))}
      asset = bank(Pattern.new(count: 0, delay: 0.1))
      cue = game.output.play_pattern(asset, {"b" => sounds["b"]}, "tap", streams: files)
      game.render(4800)
      game.events.should be_empty
      game.output.play(sounds["b"])
      game.render(64).first.should eq(0.5_f32)
      event = game.events.first.as(A::CueFinished)
      event.cue.should eq(cue)
      event.kind.failed?.should be_true
      event.error.should match(/Could not open audio stream/)
      game.render(48000)
      game.events.size.should eq(1)
    ensure
      game.try(&.close)
    end
  end
end

module BankPatternSpec
  def self.limited_bank(policy = "stop_oldest", limit = 1, release_ms = 0.0, cooldown = 0.0)
    tree = bank(nil, cooldown).to_json_any
    raw = tree["groups"]["tap"].as_h
    raw["voice_policy"] = JSON::Any.new(policy)
    raw["max_voices"] = JSON::Any.new(limit.to_i64)
    raw["voice_release_ms"] = JSON::Any.new(release_ms)
    A::SfxBank.from_json(tree)
  end

  describe "bank voice policy" do
    it "keeps legacy suppression, round trips settings and rejects malformed policies" do
      legacy = bank.to_json_any
      legacy["groups"]["tap"].as_h["max_voices"] = JSON::Any.new(1_i64)
      player = A::SfxBankPlayer.new(A::SfxBank.from_json(legacy), sounds, A::Mixer.new)
      player.trigger("tap").should_not be_nil
      player.trigger("tap").should be_nil
      player.last_skip.should eq("Group voice limit")
      group = limited_bank("stop_quietest", release_ms: 1.5).to_json_any["groups"]["tap"]
      group["voice_policy"].should eq("stop_quietest")
      group["voice_release_ms"].should eq(1.5)
      expect_raises(ArgumentError) { limited_bank("unknown") }
      expect_raises(ArgumentError) { limited_bank(release_ms: -0.01) }
      expect_raises(ArgumentError) { limited_bank(release_ms: 60001) }
    end

    it "uses live gain, then age, preserving notifications and unrelated voices" do
      mixer = A::Mixer.new
      player = A::SfxBankPlayer.new(limited_bank("stop_quietest", 2), sounds, mixer)
      outside = mixer.play(sounds["b"], gain: 0)
      a = (player.trigger("tap") || fail "Expected a bank voice").voice
      b = (player.trigger("tap") || fail "Expected a bank voice").voice
      mixer.gain(b, 0.1)
      render(mixer, 16)
      c = (player.trigger("tap") || fail "Expected a bank voice").voice
      mixer.active?(b).should be_false
      mixer.active?(a).should be_true
      player.trigger("tap").should_not be_nil
      mixer.active?(a).should be_false
      mixer.active?(c).should be_true
      mixer.active?(outside).should be_true
      mixer.drain_events.map { |e| {e.voice, e.kind.stopped?, e.sample_frame} }.should eq([{b, true, 16_u64}, {a, true, 16_u64}])
    end

    it "holds the old sound through cooldown, a full completion queue or a missing replacement stream" do
      mixer = A::Mixer.new(max_voices: 2)
      player = A::SfxBankPlayer.new(limited_bank(cooldown: 0.001), {"a" => sounds["a"]}, mixer,
        streams: {"b" => A::MusicStream.new("missing-variation.wav")})
      first = (player.trigger("tap") || fail "Expected a bank voice").voice
      player.trigger("tap").should be_nil
      player.last_skip.should eq("Cooldown")
      render(mixer, 48)
      mixer.stop(mixer.play(sounds["b"]))
      player.trigger("tap").should be_nil
      player.last_skip.should eq("Mixer full")
      mixer.drain_events
      expect_raises(A::Error) { player.trigger("tap") }
      mixer.active?(first).should be_true
      mixer.drain_events.should be_empty
      render(mixer, 12).first.should eq(0.25_f32)
    end

    it "swaps private pattern streams and clips in one mixer slot without leaking completions" do
      file = stream_file(9600)
      mixer = A::Mixer.new(max_voices: 1)
      player = A::SfxBankPlayer.new(limited_bank, {"b" => A::Sound.new(Slice(Float32).new(9600, 0.5_f32))}, mixer, streams: {"a" => A::MusicStream.new(file.path)})
      run = player.start_pattern("tap", Pattern.new(count: 4, interval: 0.05))
      buffer = render(mixer, 7201)
      run.skipped.should eq(0)
      [0, 2400, 4800, 7200].map { |frame| buffer[frame * 2] }.should eq([0.25_f32, 0.5_f32, 0.25_f32, 0.5_f32])
      render(mixer, 4800)
      run.playing?.should be_false
      mixer.drain_events.should be_empty
    ensure
      mixer.try(&.close)
      file.try(&.delete)
    end

    it "keeps the release envelope independent of spatial gain updates and block size" do
      [1, 7, 48, 96].each do |frames|
        mixer = A::Mixer.new
        player = A::SfxBankPlayer.new(limited_bank(release_ms: 1.0), sounds, mixer)
        first = (player.trigger("tap") || fail "Expected a bank voice").voice
        result = player.trigger("tap") || fail "Expected a replacement"
        result.replaced.should eq(first)
        mixer.gain(first, 0.5)
        output = [] of Float32
        while output.size < 192
          output.concat(render(mixer, frames))
        end
        output[0].should eq(0.625_f32)
        output[48].should be_close(0.5625, 0.0001)
        output[96].should eq(0.5_f32)
        mixer.drain_events.map(&.sample_frame).should eq([48_u64])
      end
    end

    it "shares the clip budget with a later start while a release ends mid-block" do
      mixer = A::Mixer.new(max_real_clips: 1)
      player = A::SfxBankPlayer.new(limited_bank(release_ms: 1.0), sounds, mixer)
      player.trigger("tap").should_not be_nil
      player.trigger("tap", gain_scale: 0.1_f32).should_not be_nil
      mixer.play(sounds["b"], at: 48_u64, priority: 10)
      buffer = render(mixer, 96)
      buffer.first.should eq(0.25_f32)
      buffer[48].should be_close(0.125, 0.0001)
      buffer[96].should eq(0.5_f32)
    end

    it "ends a stolen stream on the exact fade frame across render boundaries" do
      file = stream_file
      mixer = A::Mixer.new(max_voices: 2)
      player = A::SfxBankPlayer.new(limited_bank(release_ms: 1.0), {"b" => sounds["b"]}, mixer, streams: {"a" => A::MusicStream.new(file.path)})
      first = (player.trigger("tap") || fail "Expected a bank voice").voice
      render(mixer, 5)
      second = (player.trigger("tap") || fail "Expected a bank voice").voice
      player.trigger("tap").should be_nil
      player.last_skip.should eq("Mixer full")
      render(mixer, 24).first.should eq(0.75_f32)
      mixer.active?(first).should be_true
      mixer.gain(first, 1) # The Sound tab reapplies distance gain after triggering.
      buffer = render(mixer, 50)
      buffer.first.should be_close(0.625, 0.0001)
      buffer[48].should eq(0.5_f32)
      mixer.active?(first).should be_false
      mixer.active?(second).should be_true
      mixer.drain_events.map { |e| {e.voice, e.kind.stopped?, e.sample_frame} }.should eq([{first, true, 53_u64}])
    ensure
      mixer.try(&.close)
      file.try(&.delete)
    end
  end
end
