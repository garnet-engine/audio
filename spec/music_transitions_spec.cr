require "spec"
require "../src/garnet-audio"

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
