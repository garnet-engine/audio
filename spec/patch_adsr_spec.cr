require "spec"
require "../src/garnet-audio/plugin"

module PatchAdsrSpec
  alias A = Garnet::Audio

  def self.tree(attack = 0.0005, decay = 0.00025, sustain = 0.5, release = 0.0005)
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":0,
       "nodes":{
         "key":{"type":"trigger"},
         "lift":{"type":"trigger"},
         "shape":{"type":"adsr","properties":{"attack":#{attack},"decay":#{decay},"sustain":#{sustain},"release":#{release}}},
         "end":{"type":"output","properties":{"gain":1}}
       },"edges":[
         {"from":["key","out"],"to":["shape","trigger"]},
         {"from":["lift","out"],"to":["shape","note_off"]},
         {"from":["shape","out"],"to":["end","signal"]}
       ]}
      JSON
  end

  def self.render(source, frames, rate = 8000)
    pcm = Slice(Float32).new(frames * 2)
    written = source.render(pcm, rate)
    Array.new(written) do |i|
      pcm[i * 2].should eq(pcm[i * 2 + 1])
      pcm[i * 2]
    end
  end

  describe A::PatchSource do
    it "holds until key up and ends the voice after the last release sample" do
      doc = tree
      doc["edges"].as_a << JSON.parse(%({"from":["shape","finished"],"to":["end","finish"]}))
      patch = A::SoundPatch.from_json(doc)
      JSON.parse(patch.to_json).should eq(doc)
      source = A::PatchSource.new(patch)
      source.trigger("key", at_frame: 2_i64)
      source.trigger("lift", at_frame: 11_i64)
      samples = render(source, 6) + render(source, 5) + render(source, 9)
      samples.should eq([0, 0, 0, 0.25, 0.5, 0.75, 1, 0.75, 0.5, 0.5, 0.5, 0.5, 0.375, 0.25, 0.125])
      source.trigger_state["shape.peak"][:last_frame].should eq(6)
      source.trigger_state["shape.sustained"][:last_frame].should eq(8)
      source.trigger_state["shape.finished"].should eq({count: 1_i64, last_frame: 15_i64})
      source.finished?.should be_true
    end

    it "releases partway through attack, ignores extra key ups and retriggers from the current level" do
      source = A::PatchSource.new(A::SoundPatch.from_json(tree))
      source.trigger("key")
      source.trigger("lift", at_frame: 2_i64)
      source.trigger("lift", at_frame: 3_i64)
      source.trigger("key", at_frame: 4_i64)
      render(source, 10).should eq([0, 0.25, 0.5, 0.375, 0.25, 0.4375, 0.625, 0.8125, 1, 0.75])
      source.trigger_state["shape.peak"][:count].should eq(1)
      source.trigger_state["shape.finished"][:count].should eq(0)
    end

    it "handles instantaneous stages, starts an unwired attack on play and routes a sustain event" do
      doc = tree(0, 0, 0.75, 0)
      doc["edges"].as_a.shift
      doc["edges"].as_a << JSON.parse(%({"from":["shape","sustained"],"to":["marker","trigger"]}))
      doc["nodes"].as_h["marker"] = JSON.parse(%({"type":"trigger_delay","properties":{"delay":0.0005}}))
      doc["edges"].as_a << JSON.parse(%({"from":["marker","out"],"to":["end","finish"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      source.trigger("lift", at_frame: 2_i64)
      render(source, 8).should eq([0.75, 0.75, 0, 0])
      source.trigger_state["shape.peak"][:last_frame].should eq(0)
      source.trigger_state["shape.sustained"][:last_frame].should eq(0)
      source.trigger_state["shape.finished"][:last_frame].should eq(2)
    end

    it "gives note off priority and never sends a stale completion on an exact-boundary restart" do
      source = A::PatchSource.new(A::SoundPatch.from_json(tree(0, 0, 1)))
      source.trigger("lift")
      source.trigger("key")
      source.trigger("key", at_frame: 1_i64)
      source.trigger("lift", at_frame: 2_i64)
      source.trigger("key", at_frame: 6_i64)
      render(source, 8).should eq([0, 1, 1, 0.75, 0.5, 0.25, 1, 1])
      source.trigger_state["shape.finished"][:count].should eq(0)
    end

    it "keeps note timing independent of render block size at game rate" do
      patch = A::SoundPatch.from_json(tree(0.001, 0.002, 0.25, 0.004))
      a = A::PatchSource.new(patch)
      b = A::PatchSource.new(patch)
      {a, b}.each do |voice|
        voice.trigger("key", at_frame: 13_i64)
        voice.trigger("lift", at_frame: 107_i64)
      end
      pcm = render(a, 512, 48000)
      chunks = [13, 48, 3, 43, 1, 191, 213].flat_map { |size| render(b, size, 48000) }
      chunks.should eq(pcm)
      pcm[107].should be_close(1.0 - 0.75 * 46 / 96, 0.00001)
      a.trigger_state.should eq(b.trigger_state)
      a.trigger_state["shape.sustained"][:count].should eq(0)
      a.trigger_state["shape.finished"][:last_frame].should eq(299)
    end

    it "samples connected controls at the start of each stage and respects curvature" do
      doc = tree
      props = doc["nodes"]["shape"]["properties"].as_h
      %w[attack_curve decay_curve release_curve].each { |name| props[name] = JSON.parse("2") }
      doc["nodes"].as_h["floor"] = JSON.parse(%({"type":"parameter","properties":{"value":1}}))
      doc["edges"].as_a << JSON.parse(%({"from":["floor","out"],"to":["shape","sustain"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      source.trigger("key")
      attack = render(source, 4)
      attack.should eq([0, 0.0625, 0.25, 0.5625])
      attack.each_with_index do |level, frame|
        A::PatchSource.adsr_level(0.0, 1.0, frame / 4.0, 2.0).should eq(level)
      end
      source.parameter("floor", 0.5)
      render(source, 1).should eq([1])
      source.parameter("floor", 0.25)
      render(source, 2).should eq([0.875, 0.5])
      source.trigger("lift")
      render(source, 5).should eq([0.5, 0.46875, 0.375, 0.21875, 0])
    end
  end
end
