require "spec"
require "../src/garnet-audio/plugin"

module PatchEventsSpec
  alias A = Garnet::Audio

  def self.chain(port = "finished", *, speed = 1.0, looped = false)
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":0,
       "nodes":{
         "start":{"type":"trigger","properties":{"on_play":1}},
         "halt":{"type":"trigger"},
         "lead":{"type":"clip","properties":{"clip":"a","speed":#{speed},"loop":#{looped ? 1 : 0}}},
         "tail":{"type":"clip","properties":{"clip":"b"}},
         "mix":{"type":"add"},
         "end":{"type":"output","properties":{"gain":1}}
       },"edges":[
         {"from":["start","out"],"to":["lead","trigger"]},
         {"from":["halt","out"],"to":["lead","stop"]},
         {"from":["lead","#{port}"],"to":["tail","trigger"]},
         {"from":["lead","out"],"to":["mix","a"]},
         {"from":["tail","out"],"to":["mix","b"]},
         {"from":["mix","out"],"to":["end","signal"]},
         {"from":["tail","finished"],"to":["end","finish"]}
       ]}
      JSON
  end

  def self.clips
    {"a" => A::Sound.new(Slice(Float32).new(6, 0.25_f32)),
     "b" => A::Sound.new(Slice(Float32).new(4, 0.5_f32))}
  end

  def self.render(source, frames)
    pcm = Slice(Float32).new(frames * 2, -1_f32)
    written = source.render(pcm, 48000)
    Array.new(written) { |i| pcm[2 * i] }
  end

  describe A::PatchSource do
    it "captures individual clip channels and the exact pulse that ends playback" do
      sounds = clips
      sounds["a"] = A::Sound.new(Slice[0.25_f32, -0.5_f32, 0_f32, 0_f32])
      source = A::PatchSource.new(A::SoundPatch.from_json(chain), sounds)
      signal = source.probe("lead")
      render(source, 1)
      signal[0].should eq({0.25, -0.5})
      pulse = source.probe("tail.finished")
      render(source, 20).size.should eq(3)
      pulse.size.should eq(4)
      pulse.first_frame.should eq(1)
      pulse[3].should eq({1.0, 1.0})
      source.finished?.should be_true
    end

    it "chains a pitched clip and releases the voice on the first frame after the tail" do
      doc = chain(speed: 0.75)
      patch = A::SoundPatch.from_json(doc)
      JSON.parse(patch.to_json).should eq(doc)
      source = A::PatchSource.new(patch, clips)
      render(source, 4).should eq([0.25] * 4)
      render(source, 9).should eq([0.5, 0.5])
      source.finished?.should be_true
      source.frame.should eq(6)
      source.trigger_state["lead.finished"].should eq({count: 1_i64, last_frame: 4_i64})
      source.trigger_state["tail.finished"][:last_frame].should eq(6)
      source.trigger_state["lead.looped"][:count].should eq(0)
      source.trigger_state("lead.finished").should eq(source.trigger_state["lead.finished"])
      source.trigger_state("lead.unknown").should be_nil
      game = A::Headless.new
      cue = game.output.play_patch(patch, clips)
      game.render(7).to_a.should eq([0.25] * 8 + [0.5] * 4 + [0.0] * 2)
      events = game.events
      events.size.should eq(1)
      event = events.first.as(A::CueFinished)
      event.cue.should eq(cue)
      event.kind.finished?.should be_true
      game.engine.mixer.voice_count.should eq(0)
    ensure
      game.try(&.close)
    end

    it "fans out one completion after a live speed change, without firing on decoder look-ahead" do
      path = File.tempname("patch-speed", ".wav")
      wav = A::Recording.new(48000, 1)
      wav.append(Slice(Float32).new(4, 0.25_f32))
      wav.write_wav(path, bits: 32)
      doc = chain
      doc["nodes"].as_h["rate"] = JSON.parse(%({"type":"parameter","properties":{"value":1}}))
      # A second wire from the lead schedules a stop one sample into the tail.
      doc["nodes"].as_h["delay"] = JSON.parse(%({"type":"trigger_delay","properties":{"delay":0.000021}}))
      edges = doc["edges"].as_a
      edges.last.as_h["from"] = JSON.parse(%(["tail","stopped"]))
      edges << JSON.parse(%({"from":["rate","out"],"to":["lead","speed"]}))
      edges << JSON.parse(%({"from":["lead","finished"],"to":["delay","trigger"]}))
      edges << JSON.parse(%({"from":["delay","out"],"to":["tail","stop"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc), {"b" => clips["b"]}, streams: {"a" => A::MusicStream.new(path)})
      render(source, 2).should eq([0.25, 0.25])
      source.parameter("rate", 0.5)
      render(source, 4).should eq([0.25] * 4)
      source.trigger_state["lead.finished"][:count].should eq(0)
      render(source, 5).should eq([0.5])
      source.trigger_state["lead.finished"][:last_frame].should eq(6)
      source.trigger_state["tail.stopped"][:last_frame].should eq(7)
      source.finished?.should be_true
      source.stream_buffer_bytes.should eq(0)
    ensure
      source.try(&.close)
      File.delete?(path) if path
    end

    it "keeps loop events sample accurate across refills and retriggers with a streamed clip" do
      path = File.tempname("patch-loop", ".wav")
      wav = A::Recording.new(48000, 1)
      wav.append(Slice(Float32).new(4101, 0.25_f32))
      wav.write_wav(path, bits: 32)
      doc = chain("looped", speed: 1.5, looped: true)
      doc["edges"].as_a.pop
      patch = A::SoundPatch.from_json(doc)
      source = A::PatchSource.new(patch, {"b" => clips["b"]}, streams: {"a" => A::MusicStream.new(path)})
      source.trigger("start", at_frame: 6000_i64)
      pcm = render(source, 2734) + render(source, 1) + render(source, 6300)
      accents = pcm.each_index.select { |i| pcm[i] > 0.5 }.to_a
      accents.should eq([2734, 2735, 5468, 5469, 8734, 8735])
      source.trigger_state["lead.looped"].should eq({count: 3_i64, last_frame: 8734_i64})
      source.trigger_state["lead.finished"][:count].should eq(0)
      source.trigger_state["tail.finished"][:count].should eq(3)
    ensure
      source.try(&.close)
      File.delete?(path) if path
    end

    it "gives stop priority, ignores repeated stops and lets a stopped clip restart" do
      doc = chain("stopped", looped: true)
      doc["edges"].as_a.pop
      source = A::PatchSource.new(A::SoundPatch.from_json(doc), clips)
      source.trigger("halt", at_frame: 2_i64)
      source.trigger("start", at_frame: 2_i64)
      source.trigger("halt", at_frame: 3_i64)
      source.trigger("start", at_frame: 5_i64)
      render(source, 7).should eq([0.25, 0.25, 0.5, 0.5, 0.0, 0.25, 0.25])
      source.trigger_state["lead.stopped"].should eq({count: 1_i64, last_frame: 2_i64})
      source.trigger_state["lead.finished"][:count].should eq(0)
    end

    it "routes the selected outlet through a subpatch trigger without ending the outer voice" do
      doc = chain
      doc.as_h["subpatches"] = JSON.parse({"nested" => {"patch" => chain}}.to_json)
      doc["nodes"].as_h["tail"] = JSON.parse(%({"type":"patch:nested"}))
      doc["edges"].as_a.pop
      doc["edges"][2].as_h["to"] = JSON.parse(%(["tail","start"]))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc), clips)
      render(source, 10).should eq([0.25] * 6 + [0.5] * 2 + [0.0] * 2)
      source.trigger_state["tail.start"][:last_frame].should eq(3)
      source.trigger_state["tail.lead.finished"][:last_frame].should eq(6)
      source.finished?.should be_false
    end

    it "validates outlet names, types and dependencies" do
      expect_raises(ArgumentError, /Invalid output/) { A::SoundPatch.from_json(chain("typo")) }
      expect_raises(ArgumentError, /signal to trigger/) { A::SoundPatch.from_json(chain("out")) }
      doc = chain
      doc["edges"][3].as_h["from"] = JSON.parse(%(["lead","looped"]))
      expect_raises(ArgumentError, /trigger to signal/) { A::SoundPatch.from_json(doc) }
      doc = chain
      doc["edges"][0].as_h["from"] = JSON.parse(%(["tail","finished"]))
      expect_raises(ArgumentError, /cycle/) { A::SoundPatch.from_json(doc) }
    end
  end
end
