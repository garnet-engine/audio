require "spec"
require "../src/garnet-audio/plugin"

module PatchRegionSpec
  alias A = Garnet::Audio

  def self.patch(first = 2, limit = 10, loop_first = 4, loop_limit = 7, *, looped = true, speed = 1.0)
    A::SoundPatch.from_json(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":0,"nodes":{
        "hit":{"type":"trigger","properties":{"on_play":1}},
        "lift":{"type":"trigger"},
        "sample":{"type":"clip","properties":{"clip":"key","loop":#{looped ? 1 : 0},"speed":#{speed},
          "start_time":#{first / 48000},"end_time":#{limit / 48000},"loop_start":#{loop_first / 48000},"loop_end":#{loop_limit / 48000}}},
        "output":{"type":"output","properties":{"gain":1}}
      },"edges":[
        {"from":["hit","out"],"to":["sample","trigger"]},
        {"from":["lift","out"],"to":["sample","release"]},
        {"from":["sample","out"],"to":["output","signal"]},
        {"from":["sample","finished"],"to":["output","finish"]}
      ]}
      JSON
  end

  def self.voice(graph, rate = 48000)
    sound = A::Sound.new(Slice(Float32).new(32) { |i| (i // 2) / 16_f32 }, rate)
    A::PatchSource.new(graph, {"key" => sound})
  end

  def self.render(source, frames, rate = 48000)
    pcm = Slice(Float32).new(frames * 2)
    count = source.render(pcm, rate)
    Array.new(count) { |i| pcm[i * 2] * 16 }
  end

  describe A::PatchSource do
    it "trims both ends and holds the last frame during fractional look-ahead" do
      source = voice(patch(looped: false, speed: 0.5))
      render(source, 24).should eq((4..18).map { |i| i / 2.0 } + [9.0])
      source.trigger_state["sample.finished"][:last_frame].should eq(16)
    end

    it "plays the intro once, loops the middle then releases through the tail" do
      source = voice(patch)
      source.trigger("lift", at_frame: 6_i64)
      render(source, 5).should eq([2, 3, 4, 5, 6])
      render(source, 10).should eq([4, 5, 6, 7, 8, 9])
      source.trigger_state["sample.looped"].should eq({count: 1_i64, last_frame: 5_i64})
      source.trigger_state["sample.finished"][:last_frame].should eq(11)
    end

    it "uses loop start for interpolation, carries overshoot and rearms the loop on retrigger" do
      source = voice(patch(speed: 1.5))
      source.trigger("lift", at_frame: 5_i64)
      source.trigger("hit", at_frame: 6_i64)
      render(source, 11).should eq([2, 3.5, 5, 5, 5, 6.5, 2, 3.5, 5, 5, 5])
      source.trigger_state["sample.looped"][:count].should eq(2)
    end

    it "accepts a release on the wrap frame and respects the source sample rate" do
      source = voice(patch(4, 20, 8, 14), 24000)
      source.trigger("lift", at_frame: 5_i64)
      render(source, 16, 24000).should eq([2, 3, 4, 5, 6, 7, 8, 9])
      source.trigger_state["sample.looped"][:count].should eq(0)
    end

    it "matches PCM across decoder blocks, fractional seams, restarts and release after a nonzero seek" do
      path = File.tempname("clip-regions", ".wav")
      wav = A::Recording.new(24000, 1)
      wav.append(Slice(Float32).new(12000) { |i| (i % 97 - 48) / 64_f32 })
      wav.write_wav(path, bits: 32)
      sound = File.open(path, "rb") { |io| A::Sound.decode(io) }
      graph = patch(5001, 20257, 9321, 15073, speed: 0.75)
      ram = A::PatchSource.new(graph, {"key" => sound})
      disk = A::PatchSource.new(graph, streams: {"key" => A::MusicStream.new(path)})
      [ram, disk].each do |voice|
        voice.trigger("hit", at_frame: 17511_i64)
        voice.trigger("lift", at_frame: 32000_i64)
      end
      [1, 4096, 8933, 4500, 18432, 16000].each do |frames|
        (render(ram, frames) == render(disk, frames)).should be_true
      end
      ram.finished?.should be_true
      disk.finished?.should be_true
      disk.trigger_state.should eq(ram.trigger_state)
      disk.trigger_state["sample.looped"][:count].should eq(2)
      disk.stream_buffer_bytes.should eq(0)
    ensure
      disk.try(&.close)
      File.delete?(path) if path
    end

    it "defaults the loop to the trim and handles a single-frame loop with overshoot" do
      source = voice(patch(3, 4, 0, 0, speed: 3.5))
      render(source, 5).should eq([3, 3, 3, 3, 3])
      source.trigger_state["sample.looped"][:count].should eq(4)
      source.trigger("lift")
      render(source, 1).should be_empty
      source.finished?.should be_true
    end

    it "stops safely if a replacement asset is shorter than the authored loop start" do
      source = voice(patch(2, 0, 18, 0))
      expect_raises(A::Error, /Loop starts past end/) { render(source, 20) }
      source.finished?.should be_true
    end

    it "rejects inverted, empty or out-of-trim regions" do
      expect_raises(ArgumentError) { patch(5, 5, 0, 0) }
      expect_raises(ArgumentError) { patch(2, 9, 1, 5) }
      expect_raises(ArgumentError) { patch(2, 9, 5, 5) }
      expect_raises(ArgumentError) { patch(2, 9, 5, 10) }
    end
  end
end
