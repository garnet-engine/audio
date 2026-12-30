require "spec"
require "../src/garnet-audio/plugin"

module PatchStreamSpec
  alias A = Garnet::Audio

  def self.patch(looping = true, duration = 0.0, other = "sample")
    A::SoundPatch.from_json(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":#{duration},"nodes":{
        "out":{"type":"output","properties":{"gain":0.5}},
        "hit":{"type":"trigger"},
        "speed":{"type":"parameter","properties":{"minimum":0.05,"maximum":4,"value":0.5}},
        "a":{"type":"clip","properties":{"clip":"sample","loop":#{looping ? 1 : 0}}},
        "b":{"type":"clip","properties":{"clip":"#{other}","speed":3.75,"loop":#{looping ? 1 : 0}}},
        "unused":{"type":"clip","properties":{"clip":"missing"}},
        "sum":{"type":"add"}
      },"edges":[
        {"from":["speed","out"],"to":["a","speed"]},
        {"from":["hit","out"],"to":["b","trigger"]},
        {"from":["a","out"],"to":["sum","a"]},
        {"from":["b","out"],"to":["sum","b"]},
        {"from":["sum","out"],"to":["out","signal"]}
      ]}
      JSON
  end

  def self.sample(frames = 5101, rate = 48000, &)
    path = File.tempname("patch-stream", ".wav")
    wav = A::Recording.new(rate, 2)
    wav.append(Slice(Float32).new(frames * 2) { |i| (i % 37 - 18) / 32_f32 }) if frames > 0
    wav.write_wav(path, bits: 32)
    yield path
  ensure
    File.delete?(path) if path
  end

  def self.compare(path, graph)
    sound = File.open(path, "rb") { |io| A::Sound.decode(io) }
    ram = A::PatchSource.new(graph, {"sample" => sound})
    disk = A::PatchSource.new(graph, streams: {"sample" => A::MusicStream.new(path)})
    disk.stream_count.should eq(2)
    [ram, disk].each do |source|
      [8, 2192, 8193, 17517].each { |frame| source.trigger("hit", at_frame: frame.to_i64) }
    end
    [1, 25, 8165, 1, 1, 5120, 9037].each do |frames|
      actual = Slice(Float32).new(frames * 2)
      expected = Slice(Float32).new(frames * 2)
      disk.render(actual, 48000).should eq(frames)
      ram.render(expected, 48000).should eq(frames)
      (actual == expected).should be_true
      if frames == 5120
        [ram, disk].each(&.parameter("speed", 3.6, 2048))
      end
    end
    disk.stream_buffer_bytes.should eq(2 * 4096 * 2 * sizeof(Float32))
    disk.close
    disk.stream_buffer_bytes.should eq(0)
  ensure
    disk.try(&.close)
  end

  describe A::PatchSource do
    it "matches resident PCM across fractional refills, wraparound, speed ramps and independent retriggers" do
      sample { |path| compare(path, patch) }
      sample(4096, 24000) { |path| compare(path, patch) }
      sample(1) { |path| compare(path, patch) }
    end

    it "holds the last interpolated frame then goes silent until the next trigger" do
      sample(4096) { |path| compare(path, patch(false)) }
    end

    it "plays beyond the default PCM frame limit through Output without measuring first" do
      path = File.tempname("patch-long", ".wav")
      wav = A::Recording.new(8000, 1)
      wav.append(Slice(Float32).new(60 * 8000, 0_f32))
      wav.append(Slice(Float32).new(8000, 0.5_f32))
      wav.write_wav(path, bits: 32)
      game = A::Headless.new
      cue = game.output.play_patch(patch(false), streams: {"sample" => A::MusicStream.new(path)}, parameters: {"speed" => 4.0})
      # At 4x speed, fifteen seconds of rendering crosses 2,880,000 source frames.
      150.times { game.render(4800) }
      game.render(32).last.should eq(0.25_f32)
      game.events.should be_empty
      game.output.stop(cue)
      game.render(1)
      game.engine.mixer.voice_count.should eq(0)
    ensure
      game.try(&.close)
      File.delete?(path) if path
    end

    it "prefers explicit PCM and releases streams on duration and mixer stop" do
      sample do |path|
        files = {"sample" => A::MusicStream.new(path), "other" => A::MusicStream.new(path + ".missing")}
        pcm = {"other" => A::Sound.new(Slice[0_f32, 0_f32])}
        source = A::PatchSource.new(patch(true, 0.001, "other"), pcm, streams: files)
        source.stream_count.should eq(1)
        source.render(Slice(Float32).new(128), 48000).should eq(48)
        source.finished?.should be_true
        source.stream_buffer_bytes.should eq(0)
        mixer = A::Mixer.new
        live = A::PatchSource.new(patch, streams: files)
        voice = mixer.play_source(live)
        mixer.render(Slice(Float32).new(16))
        live.stream_buffer_bytes.should be > 0
        mixer.stop(voice)
        live.stream_buffer_bytes.should eq(0)
      ensure
        mixer.try(&.close)
      end
    end

    it "reports missing and empty files as one failed cue even if the clip is waiting for a trigger" do
      sample do |path|
        sample(0) do |empty|
          game = A::Headless.new
          [empty, path + ".missing"].each do |bad|
            files = {"sample" => A::MusicStream.new(path), "other" => A::MusicStream.new(bad)}
            cue = game.output.play_patch(patch(other: "other"), streams: files)
            game.render(32)
            events = game.events
            events.size.should eq(1)
            completion = events.first.as(A::CueFinished)
            completion.cue.should eq(cue)
            completion.kind.failed?.should be_true
            game.engine.mixer.voice_count.should eq(0)
          end
        ensure
          game.try(&.close)
        end
      end
    end
  end
end
