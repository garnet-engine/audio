require "spec"
require "../src/garnet-audio/plugin"

module MusicTransitionsSpec
  alias A = Garnet::Audio

  def self.clip(level = 0.25_f32, frames = 128, rate = 48000)
    A::Sound.new(Slice(Float32).new(frames * 2, level), rate)
  end

  def self.render(mixer, frames)
    buffer = Slice(Float32).new(frames * 2)
    mixer.render(buffer)
    buffer
  end

  describe A::Mixer do
    it "keeps a shared stem level when both states give it the same gain" do
      mixer = A::Mixer.new
      voice = mixer.play(clip, gain: 0.5)
      mixer.ramp_voice_gain(voice, 0.5, duration_frames: 64_u64, equal_power: true)
      render(mixer, 65).each(&.should(be_close(0.125, 0.00001)))
    end

    it "finishes the audible fade while the next grid change is queued and replaceable" do
      mixer = A::Mixer.new
      voice = mixer.play(clip, gain: 0.0)
      mixer.ramp_voice_gain(voice, 1, duration_frames: 32_u64)
      render(mixer, 8)
      mixer.ramp_voice_gain(voice, 0.5, start_frame: 40_u64)
      render(mixer, 8)
      mixer.ramp_voice_gain(voice, 0, start_frame: 48_u64)
      pcm = render(mixer, 40)
      pcm[0].should be_close(0.125, 0.00001)
      pcm[48].should eq(0.25_f32)
      pcm[64].should eq(0_f32)
    end
  end
end

module MusicTransitionsSpec
  alias Rule = A::MusicTransition

  def self.song(*rules : Rule, bpm = 120.0, extra : A::MusicStem? = nil)
    states = {"quiet" => A::MusicState.new("quiet", {"pad" => 0_f32}),
              "loud"  => A::MusicState.new("loud", {"pad" => 1_f32}),
              "end"   => A::MusicState.new("end", {"pad" => 0.5_f32})}
    A::AdaptiveMusic.new(bpm, stems: [A::MusicStem.new("pad", "pad.wav"), extra].compact,
      states: states, initial_state: "quiet", transitions: rules.to_a)
  end

  def self.player(mixer, song)
    sounds = {"pad.wav" => clip, "hit.wav" => clip(0.5_f32, 4)}
    A::AdaptiveMusicPlayer.new(A::AdaptiveMusic.from_json(song.to_json), sounds, mixer)
  end

  describe A::AdaptiveMusic do
    it "resolves directed rules before destination, source and global fallbacks regardless of order" do
      music = song(Rule.new("*", "*", "now"), Rule.new("quiet", "*", "beat"),
        Rule.new("*", "loud", "division"), Rule.new("quiet", "loud", "bar", 2))
      loaded = A::AdaptiveMusic.from_json(music.to_json)
      loaded.transitions.should eq(music.transitions)
      loaded.transition("quiet", "loud").count.should eq(2)
      loaded.transition("end", "loud").grid.should eq("division")
      loaded.transition("quiet", "end").grid.should eq("beat")
      loaded.transition("loud", "quiet").grid.should eq("now")
    end

    it "rejects invalid pairs, times, grids and loop references" do
      pair = Rule.new("quiet", "loud")
      expect_raises(ArgumentError) { song(pair, pair) }
      [pair.copy_with(to: "missing"), pair.copy_with(curve: "wrong"), pair.copy_with(count: 0),
       pair.copy_with(grid: "loop", anchor: "missing"), pair.copy_with(grid: "wrong"),
       pair.copy_with(lead_beats: 1.0), pair.copy_with(fade_beats: -1.0)].each do |invalid|
        expect_raises(ArgumentError) { song(invalid) }
      end
      expect_raises(ArgumentError) { Rule.from_json_any(JSON.parse(%({"from":"quiet","to":"loud","fade_beats":"short"}))) }
    end

    it "plays a pickup before the first available grid slot and fades linearly from the scheduled downbeat" do
      mixer = A::Mixer.new
      music = song(Rule.new("quiet", "loud", "division", 4, 0.25, "linear", "hit.wav", 0.125))
      track = player(mixer, music)
      track.start(at: 19_u64)
      render(mixer, 4019)
      track.transition_to("loud").should eq({12019_u64, 6000_u64})
      track.source_state.should eq("quiet")
      track.accent_frame.should eq(9019_u64)
      pcm = render(mixer, 14001)
      pcm[9998].should eq(0_f32)
      pcm[10000].should eq(0.5_f32)
      pcm[10008].should eq(0_f32)
      pcm[16000].should eq(0_f32)
      pcm[22000].should be_close(0.125, 0.0001)
      pcm[28000].should eq(0.25_f32)
      track.source_state.should eq("loud")
    end

    it "retargets from the audible source without leaving an orphan stinger or a scheduled fade" do
      mixer = A::Mixer.new
      music = song(Rule.new("quiet", "loud", "beat", accent: "hit.wav"),
        Rule.new("quiet", "end", "loop", count: 2, fade_beats: 0.0, anchor: "pad"))
      track = player(mixer, music)
      track.start
      render(mixer, 1)
      track.transition_to("loud")
      mixer.voice_count.should eq(2)
      track.transition_to("end").should eq({256_u64, 0_u64})
      mixer.voice_count.should eq(1)
      pcm = render(mixer, 25000)
      pcm[508].should eq(0_f32)
      pcm[510].should eq(0.125_f32)
      pcm[47998].should eq(0.125_f32)
      track.stop
      mixer.voice_count.should eq(0)
    end

    it "keeps the clock on absolute fractional beats across long playback and exact boundaries" do
      mixer = A::Mixer.new
      track = player(mixer, song(Rule.new("*", "*", "division", count: 7), bpm: 137.0))
      track.start
      render(mixer, 150000)
      expected = (50 * 48000 * 60.0 / 137 / 7).round.to_u64
      track.transition_to("loud")[0].should eq(expected)
      render(mixer, expected.to_i - 150000)
      track.transition_to("end")[0].should eq(expected)
    end

    it "uses the resampled anchor length while a shorter stem continues in phase" do
      mixer = A::Mixer.new
      music = song(Rule.new("quiet", "loud", "loop", anchor: "pulse", fade_beats: 0.0),
        extra: A::MusicStem.new("pulse", "pulse.wav"))
      pulse = clip(0.125_f32, 147, 44100)
      # 147 frames at 44.1 kHz last 160 mixer frames. The pad loops
      # every 128 frames and its first audible sample must be frame 32.
      pad = A::Sound.new(Slice(Float32).new(256) { |i| (i // 2).to_f32 / 128 })
      sounds = {"pad.wav" => pad, "pulse.wav" => pulse}
      track = A::AdaptiveMusicPlayer.new(A::AdaptiveMusic.from_json(music.to_json), sounds, mixer)
      track.start(at: 23_u64)
      render(mixer, 30)
      track.transition_to("loud").should eq({183_u64, 0_u64})
      pcm = render(mixer, 154)
      pcm[304].should eq(0_f32)
      pcm[306].should eq(0.25_f32)
    end

    it "rolls back a partial start if the mixer cannot reserve all the stems" do
      mixer = A::Mixer.new(max_voices: 1)
      music = song(Rule.new("*", "*", "now"), extra: A::MusicStem.new("other", "pad.wav"))
      track = player(mixer, music)
      expect_raises(A::Error) { track.start }
      track.playing?.should be_false
      track.voices.should be_empty
      mixer.voice_count.should eq(0)
    end

    it "keeps the old schedule when a replacement cannot load and stops all owned voices" do
      mixer = A::Mixer.new
      track = player(mixer, song(Rule.new("quiet", "loud", "beat", accent: "hit.wav"),
        Rule.new("quiet", "end", accent: "missing")))
      track.start
      render(mixer, 1)
      track.transition_to("loud")
      expect_raises(ArgumentError) { track.transition_to("end") }
      track.current_state.should eq("loud")
      mixer.voice_count.should eq(2)
      track.stop
      mixer.voice_count.should eq(0)
    end
  end
end

module MusicTransitionsSpec
  def self.with_stem(&)
    path = File.tempname("music-stem", ".wav")
    recording = A::Recording.new(24000, 1)
    recording.append(Slice(Float32).new(2501) { |i| (i % 100) / 400_f32 })
    recording.write_wav(path)
    yield path
  ensure
    File.delete?(path) if path
  end

  describe A::AdaptiveMusicPlayer do
    it "plays a streamed pickup once at the right frame independently of its looping stem" do
      with_stem do |path|
        music = song(Rule.new("quiet", "loud", "division", 4, 0.0, "linear", "pad.wav", 0.125))
        disk = A::Mixer.new
        ram = A::Mixer.new
        streamed = A::AdaptiveMusicPlayer.new(music, {} of String => A::Sound, disk, streams: {"pad.wav" => A::MusicStream.new(path)})
        decoded = A::AdaptiveMusicPlayer.new(music, {"pad.wav" => File.open(path) { |io| A::Sound.decode(io) }}, ram)
        [streamed, decoded].each do |track|
          track.start(19_u64)
          track.transition_to("loud").should eq({6019_u64, 0_u64})
          track.accent_frame.should eq(3019_u64)
        end
        disk.voice_count.should eq(2)
        [100, 2920, 2400, 4001, 6700].each { |count| render(disk, count).should eq(render(ram, count)) }
        disk.voice_count.should eq(1)
        disk.drain_events.map(&.voice).should eq([streamed.accent_voice])
      ensure
        disk.try(&.close)
        ram.try(&.close)
      end
    end

    it "keeps the queued pickup on an open failure and retargets even at capacity" do
      with_stem do |path|
        music = song(Rule.new("quiet", "loud", "beat", accent: "first.wav"),
          Rule.new("quiet", "end", "beat", accent: "second.wav", lead_beats: 0.5))
        mixer = A::Mixer.new(max_voices: 2)
        missing = path + ".missing"
        streams = {"first.wav" => A::MusicStream.new(path), "second.wav" => A::MusicStream.new(missing)}
        track = A::AdaptiveMusicPlayer.new(music, {"pad.wav" => clip}, mixer, streams: streams)
        track.start
        render(mixer, 1)
        track.transition_to("loud")
        prior = track.accent_voice || fail "expected pickup"
        expect_raises(A::Error, /Could not open audio stream/) { track.transition_to("end") }
        track.current_state.should eq("loud")
        track.accent_voice.should eq(prior)
        track.accent_frame.should eq(24000)
        mixer.active?(prior).should be_true
        File.copy(path, missing)
        track.transition_to("end")
        mixer.active?(prior).should be_false
        track.accent_frame.should eq(12000)
        mixer.voice_count.should eq(2)
        render(mixer, 12001).last.should be > 0
        track.stop
        mixer.voice_count.should eq(0)
        mixer.drain_events.should be_empty
      ensure
        mixer.try(&.close)
        File.delete?(missing) if missing
      end
    end

    it "matches preloaded PCM across a delayed start, resampled loop, pickup and fade" do
      with_stem do |path|
        rule = Rule.new("quiet", "loud", "loop", anchor: "pad", fade_beats: 0.1,
          accent: "hit.wav", lead_beats: 0.05)
        music = song(rule, extra: A::MusicStem.new("rhythm", "hit.wav"))
        music.loop_sounds.should eq(["pad.wav"])
        measured = [] of Int64
        stem = A::MusicStream.measure(path) { |frame| measured << frame }
        measured.should eq([4096, 5002])
        disk = A::Mixer.new
        ram = A::Mixer.new
        hit = clip(0.125_f32, 37)
        stream = A::AdaptiveMusicPlayer.new(music, {"hit.wav" => hit}, disk, streams: {"pad.wav" => stem})
        stream.streamed_stems.should eq(["pad"])
        sound = File.open(path) { |io| A::Sound.decode(io) }
        loaded = A::AdaptiveMusicPlayer.new(music, {"hit.wav" => hit, "pad.wav" => sound}, ram)
        [stream, loaded].each do |player|
          player.start(23_u64)
          player.transition_to("loud").should eq({5025_u64, 2400_u64})
          player.accent_frame.should eq(3825_u64)
        end
        expected = render(ram, 11100)
        expected[15000].should be > 0_f32
        offset = 0
        [32, 4137, 888, 6043].each do |frames|
          render(disk, frames).should eq(expected[offset, frames * 2])
          offset += frames * 2
        end
        stream.stop
        disk.voice_count.should eq(0)
      end
    end

    it "keeps independent voices for stems sharing the same recording" do
      with_stem do |path|
        music = song(Rule.new("*", "*", "now", fade_beats: 0.0),
          extra: A::MusicStem.new("second", "pad.wav"))
        music.states["quiet"].stem_gains["second"] = 1_f32
        mixer = A::Mixer.new
        player = A::AdaptiveMusicPlayer.new(music, {} of String => A::Sound, mixer,
          streams: {"pad.wav" => A::MusicStream.new(path)})
        player.start
        player.voices.values.uniq!.size.should eq(2)
        reference = A::Mixer.new
        reference.play_stream(path, loop: true)
        render(mixer, 4801).should eq(render(reference, 4801))
        player.transition_to("loud")
        render(mixer, 5231).should eq(render(reference, 5231))
      ensure
        player.try(&.stop)
        reference.try(&.close)
      end
    end

    it "requires an anchor measured at the playback rate and propagates cancellation" do
      with_stem do |path|
        music = song(Rule.new("*", "*", "loop", anchor: "pad"))
        mixer = A::Mixer.new
        [A::MusicStream.new(path), A::MusicStream.measure(path, 24000)].each do |stem|
          expect_raises(ArgumentError, /Measure loop anchor/) do
            A::AdaptiveMusicPlayer.new(music, {} of String => A::Sound, mixer, streams: {"pad.wav" => stem})
          end
        end
        expect_raises(Exception, "cancel") { A::MusicStream.measure(path) { raise "cancel" } }
        mixer.voice_count.should eq(0)
      end
    end

    it "releases earlier streams if a later stem fails to open" do
      with_stem do |path|
        mixer = A::Mixer.new
        music = song(Rule.new("*", "*"), extra: A::MusicStem.new("bass", "bass.wav"))
        streams = {"pad.wav" => A::MusicStream.new(path), "bass.wav" => A::MusicStream.new(path + ".missing")}
        player = A::AdaptiveMusicPlayer.new(music, {} of String => A::Sound, mixer, streams: streams)
        expect_raises(A::Error, /Could not open audio stream/) { player.start }
        player.playing?.should be_false
        player.voices.should be_empty
        mixer.voice_count.should eq(0)
      end
    end
  end
end

module MusicTransitionsSpec
  describe "Adaptive game cues" do
    it "queues a detached song and matches direct playback across a pickup and retarget" do
      with_stem do |path|
        music = song(Rule.new("quiet", "loud", "beat", accent: "fill.wav"),
          Rule.new("quiet", "end", "division", 4, 0.0, "linear", "fill.wav", 0.125))
        clips = {"pad.wav" => clip}
        streams = {"fill.wav" => A::MusicStream.new(path)}
        game = A::Headless.new
        mixer = A::Mixer.new
        direct = A::AdaptiveMusicPlayer.new(A::AdaptiveMusic.from_json(music.to_json), clips.dup, mixer, streams: streams)
        direct.start
        cue = game.output.play_music(music, clips, streams: streams)
        clips.clear
        streams.clear
        music.stems.clear
        music.states["end"].stem_gains.clear
        music.transitions.clear
        game.render(100).should eq(render(mixer, 100))
        %w[loud end].each do |target|
          game.output.transition_music(cue, target)
          direct.transition_to(target)
        end
        [3240, 3101, 8000].each { |size| game.render(size).should eq(render(mixer, size)) }
        game.engine.mixer.voice_count.should eq(1)
        game.events.should be_empty
        game.output.stop(cue)
        game.output.transition_music(cue, "quiet")
        game.output.stop(cue)
        game.render(1).first.should eq(0_f32)
        game.events.should eq([A::CueFinished.new(cue, :stopped)])
      ensure
        game.try(&.close)
        mixer.try(&.close)
      end
    end

    it "starts in a chosen state and routes stems and accents through the authored bus" do
      config = A::MixerConfig.new(buses: [A::BusConfig.new("score", gain: 0.5_f32)])
      game = A::Headless.new(A::Output.new(mixer_config: config))
      base = song(Rule.new("loud", "quiet", "now", fade_beats: 0.0, accent: "hit.wav"))
      music = A::AdaptiveMusic.new(base.bpm, bus: "score", stems: base.stems, states: base.states,
        initial_state: "quiet", transitions: base.transitions)
      cue = game.output.play_music(music, {"pad.wav" => clip, "hit.wav" => clip(0.5_f32)}, state: "loud")
      game.render(5).first.should eq(0.125_f32)
      game.output.transition_music(cue, "quiet")
      game.render(1).first.should eq(0.25_f32)
      game.output.stop(cue)
      game.render(1)
      game.engine.mixer.voice_count.should eq(0)
      game.events.should eq([A::CueFinished.new(cue, :stopped)])
    ensure
      game.try(&.close)
    end

    it "streams a late-bound long pickup and stops only its own voices" do
      path = File.tempname("music-accent", ".wav")
      recording = A::Recording.new(24000, 1)
      recording.append(Slice(Float32).new(61 * 24000, 0.25_f32))
      recording.write_wav(path, bits: 32)
      game = A::Headless.new
      music = song(Rule.new("quiet", "loud", "now", accent: "fill.wav", lead_beats: 1.0))
      cue = game.output.play_music(music, {"pad.wav" => clip, "fill.wav" => clip(0.75_f32)})
      game.output.transition_music(cue, "loud", accent_stream: A::MusicStream.new(path))
      game.output.play(clip(0.125_f32))
      game.render(10).last.should eq(0.375_f32)
      {% if flag?(:garnet_profile) %}
        game.engine.mixer.profile_snapshot.stream_buffer_bytes.should eq(4096 * 8)
      {% end %}
      game.output.stop(cue)
      game.render(1).first.should eq(0.125_f32)
      game.events.should eq([A::CueFinished.new(cue, :stopped)])
    ensure
      game.try(&.close)
      File.delete?(path) if path
    end

    it "reports an empty looping stream once and releases its sibling stems" do
      path = File.tempname("music-empty", ".wav")
      A::Recording.new(48000, 1).write_wav(path)
      game = A::Headless.new
      music = song(Rule.new("*", "*"), extra: A::MusicStem.new("empty", "empty.wav"))
      cue = game.output.play_music(music, {"pad.wav" => clip}, streams: {"empty.wav" => A::MusicStream.new(path)})
      game.render(32)
      events = game.events
      events.size.should eq(1)
      completion = events.first.as(A::CueFinished)
      completion.cue.should eq(cue)
      completion.kind.failed?.should be_true
      game.engine.mixer.voice_count.should eq(0)
      game.output.stop(cue)
      game.render(1)
      game.events.should be_empty
    ensure
      game.try(&.close)
      File.delete?(path) if path
    end

    it "fails a partial start once and leaves a live song running after a rejected change" do
      game = A::Headless.new
      clips = {"pad.wav" => clip}
      missing = A::MusicStream.new(File.tempname("absent-accent"))
      broken = song(Rule.new("*", "*"), extra: A::MusicStem.new("lost", "missing.wav"))
      failed = game.output.play_music(broken, clips, streams: {"missing.wav" => missing})
      music = song(Rule.new("loud", "quiet", "now", accent: "missing.wav"))
      cue = game.output.play_music(music, clips, streams: {"missing.wav" => missing}, state: "loud")
      game.output.transition_music(cue, "quiet")
      game.render(4).last.should eq(0.25_f32)
      game.engine.mixer.voice_count.should eq(1)
      events = game.events
      events.size.should eq(2)
      events.first.as(A::CueFinished).cue.should eq(failed)
      events.first.as(A::CueFinished).kind.failed?.should be_true
      events.last.as(A::OutputError).message.should contain("Could not open audio stream")
      game.output.transition_music(cue, "end", quantize_bars: 0, crossfade_beats: 0.0)
      game.render(1).first.should eq(0.125_f32)
      game.events.should be_empty
    ensure
      game.try(&.close)
    end
  end
end
