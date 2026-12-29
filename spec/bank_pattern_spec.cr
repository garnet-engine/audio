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
