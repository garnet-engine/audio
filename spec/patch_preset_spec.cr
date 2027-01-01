require "spec"
require "../src/garnet-audio/plugin"

module PatchPresetSpec
  alias A = Garnet::Audio

  def self.tree
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"nodes":{
        "out":{"type":"output","properties":{"gain":1}},
        "level":{"type":"parameter","properties":{"value":0.25}},
        "tone":{"type":"pulse","properties":{"frequency":0}},
        "stop":{"type":"trigger"}
      },"edges":[
        {"from":["tone","out"],"to":["out","signal"]},
        {"from":["level","out"],"to":["out","gain"]},
        {"from":["stop","out"],"to":["out","finish"]}
      ],"render_presets":{
        "Rise":{"frames":10,"parameters":{"level":0.5},"stream_all":false,"hits":{},
          "curves":{"level":[{"frame":4,"value":1,"step":false},{"frame":5,"value":0,"step":true},{"frame":9,"value":0.5,"step":false}]}},
        "Cut":{"frames":10,"parameters":{},"stream_all":true,"hits":{"stop":[3]},"curves":{}}
      }}
      JSON
  end

  describe "Sound patch preset playback" do
    it "starts simultaneous parent and subpatch ramps, honoring frame-zero keys and explicit overrides" do
      doc = tree
      doc.as_h["subpatches"] = JSON.parse({child: {patch: tree}}.to_json)
      doc["nodes"].as_h["tone"] = JSON.parse(%({"type":"patch:child"}))
      rise = doc["render_presets"]["Rise"]
      rise.as_h["curves"] = JSON.parse(<<-JSON)
        {"tone.level":[{"frame":0,"value":0.5,"step":true},{"frame":2,"value":1,"step":false}],
         "level":[{"frame":0,"value":1,"step":false},{"frame":2,"value":0.5,"step":false}]}
        JSON
      rise.as_h["hits"] = JSON.parse(%({"tone.stop":[2],"stop":[3]}))
      patch = A::SoundPatch.from_json(doc)
      plan = patch.preset("Rise")
      game = A::Headless.new
      game.output.play_patch(patch, preset: plan)
      game.render(4).to_a.should eq([0.5, 0.5, 0.5625, 0.5625, 0.5, 0.5, 0, 0])
      game.output.play_patch(patch, preset: plan, parameters: {"level" => 0.25})
      game.render(4).to_a.should eq([0.125, 0.125, 0.28125, 0.28125, 0.5, 0.5, 0, 0])
    ensure
      game.try(&.close)
    end

    it "rounds absolute deadlines without accumulating drift at 44.1 kHz" do
      doc = tree
      cut = doc["render_presets"]["Cut"]
      cut.as_h["frames"] = JSON.parse("48000")
      cut.as_h["hits"] = JSON.parse(%({"stop":[47999]}))
      patch = A::SoundPatch.from_json(doc)
      source = A::PatchSource.new(patch, preset: patch.preset("Cut", 44_100))
      source.render(Slice(Float32).new(88_200), 44_100).should eq(44_099)
      source.finished?.should be_true
    end

    it "keeps concurrent playback independent, including overrides and early finish events" do
      patch = A::SoundPatch.from_json(tree)
      plan = patch.preset("Rise")
      game = A::Headless.new
      one = game.output.play_patch(patch, preset: plan)
      game.render(2).last.should eq(0.625)
      two = game.output.play_patch(patch, preset: plan, parameters: {"level" => 0.125})
      game.output.patch_parameter(one, "level", 0.0)
      game.render(1).first.should eq(0.125)
      game.output.patch_trigger(one, "stop")
      game.render(1).first.should eq(0.34375)
      game.events.should eq([A::CueFinished.new(one, :finished)])
      game.render(8).last.should eq(0.5)
      game.events.should eq([A::CueFinished.new(two, :finished)])
      cut = game.output.play_patch(patch, preset: "Cut")
      game.render(4).to_a.should eq([0.25, 0.25, 0.25, 0.25, 0.25, 0.25, 0, 0])
      game.events.should eq([A::CueFinished.new(cut, :finished)])
    ensure
      game.try(&.close)
    end

    it "scales the whole timeline to the output rate and rejects mismatched prepared plans" do
      patch = A::SoundPatch.from_json(tree)
      game = A::Headless.new(A::Output.new(96_000))
      expect_raises(ArgumentError, /sample rate/) { game.output.play_patch(patch, preset: patch.preset("Cut")) }
      game.output.play_patch(patch, preset: "Rise")
      pcm = game.render(21)
      pcm[2].should eq(0.5625)
      pcm[16].should eq(1)
      pcm[18].should eq(1)
      pcm[20].should eq(0)
      pcm[36].should eq(0.5)
      pcm[40].should eq(0)
      source = A::PatchSource.new(patch, preset: patch.preset("Cut", 96_000))
      source.render(Slice(Float32).new(24), 96_000).should eq(6)
      source.finished?.should be_true
      source = A::PatchSource.new(patch, preset: "Rise")
      expect_raises(ArgumentError, /sample rate/) { source.render(Slice(Float32).new(2), 44_100) }
    ensure
      game.try(&.close)
    end

    it "keeps the final value on coincident keys and coalesces coincident hits at low rates" do
      doc = tree
      rise = doc["render_presets"]["Rise"]
      rise["curves"]["level"].as_a.unshift(JSON.parse(%({"frame":1,"value":0.125,"step":false})))
      rise["hits"].as_h["stop"] = JSON.parse("[7,8,9]")
      patch = A::SoundPatch.from_json(doc)
      plan = patch.preset("Rise", 8000)
      plan.frames.should eq(2)
      source = A::PatchSource.new(patch, preset: plan)
      pcm = Slice(Float32).new(4)
      source.render(pcm, 8000).should eq(1)
      pcm.first.should eq(0.125)
      source.trigger_state("stop").try(&.[:count]).should eq(1)
      rise["hits"].as_h.clear
      patch = A::SoundPatch.from_json(doc)
      source = A::PatchSource.new(patch, preset: patch.preset("Rise", 8000))
      source.render(pcm, 8000).should eq(2)
      pcm.last.should eq(0.5)
    end

    it "checks only the selected preset, before queuing a cue" do
      doc = tree
      bad = doc["render_presets"]["Rise"]
      bad["parameters"].as_h["removed"] = JSON.parse("0")
      patch = A::SoundPatch.from_json(doc)
      game = A::Headless.new
      expect_raises(ArgumentError, /removed/) { game.output.play_patch(patch, preset: "Rise") }
      expect_raises(ArgumentError, /Unknown patch preset/) { game.output.play_patch(patch, preset: "Missing") }
      other = A::SoundPatch.from_json(tree)
      expect_raises(ArgumentError, /another sound patch/) { game.output.play_patch(patch, preset: other.preset("Cut")) }
      game.render(16).all?(&.zero?).should be_true
      game.output.play_patch(patch, preset: "Cut")
      game.render(4).last.should eq(0)
      game.output.play_patch(patch)
      game.render(16).last.should eq(0.25)
      JSON.parse(patch.to_json).should eq(doc)
    ensure
      game.try(&.close)
    end

    it "validates values, live inputs, bounds, point counts and time ordering" do
      bad_fields = [
        %({"frames":0}), %({"frames":86400001}), %({"frames":"10"}), %({"frames":9}),
        %({"hits":{"stop":[10]}}), %({"hits":{"stop":[4,4]}}), %({"hits":{"stop":[2,1]}}),
        %({"hits":{"stop":[-1]}}), %({"hits":{"tone":[2]}}), %({"parameters":{"level":2}}),
        %({"curves":{"level":[{"frame":1,"value":-1,"step":true}]}}),
        %({"curves":{"level":[{"frame":1,"value":0}]}}), %({"curves":{"level":[]}}),
        {frames: 400, hits: {stop: (0..256).to_a}}.to_json,
      ]
      bad_fields.each do |fields|
        doc = tree
        doc["render_presets"]["Rise"].as_h.merge!(JSON.parse(fields).as_h)
        expect_raises(ArgumentError) { A::SoundPatch.from_json(doc).preset("Rise") }
      end
      doc = tree
      doc.as_h["duration"] = JSON.parse("0.0001")
      expect_raises(ArgumentError, /duration/) { A::SoundPatch.from_json(doc).preset("Rise") }
    end

    it "reproduces Workshop keys across uneven blocks and completes at the length limit" do
      patch = A::SoundPatch.from_json(tree)
      patch.preset_names.should eq(["Cut", "Rise"])
      game = A::Headless.new
      cue = game.output.play_patch(patch, preset: "Rise")
      pcm = [1, 2, 2, 3, 4].flat_map { |frames| game.render(frames).to_a }
      pcm.should eq([0.5, 0.625, 0.75, 0.875, 1, 0, 0.125, 0.25, 0.375, 0.5, 0, 0].flat_map { |v| [v, v] })
      game.events.should eq([A::CueFinished.new(cue, :finished)])
    ensure
      game.try(&.close)
    end
  end
end
