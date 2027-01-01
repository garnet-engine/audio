require "spec"
require "../src/garnet-audio/plugin"

module SoundPatchSpec
  alias A = Garnet::Audio

  def self.tree
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"duration":0.01,"nodes":{
        "out":{"type":"output","properties":{"gain":1}},
        "level":{"type":"parameter","properties":{"value":0.25}},
        "tone":{"type":"pulse","properties":{"frequency":0}}
      },"edges":[
        {"from":["tone","out"],"to":["out","signal"]},
        {"from":["level","out"],"to":["out","gain"]}
      ]}
      JSON
  end

  def self.render(source, frames)
    pcm = Slice(Float32).new(frames * 2)
    source.render(pcm, 48000).should eq(frames)
    pcm
  end

  def self.trigger_tree
    doc = tree
    doc["nodes"].as_h["hit"] = JSON.parse(%({"type":"trigger"}))
    doc["nodes"].as_h["tone"] = JSON.parse(%({"type":"envelope","properties":{"attack":0,"decay":0.0001}}))
    doc["edges"].as_a << JSON.parse(%({"from":["hit","out"],"to":["tone","trigger"]}))
    doc
  end

  def self.layered
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,
       "subpatches":{"bell":{"patch":#{trigger_tree.to_json}}},
       "nodes":{
         "first":{"type":"patch:bell","properties":{"level":0.5}},
         "second":{"type":"patch:bell"},
         "sum":{"type":"add"},
         "out":{"type":"output","properties":{"gain":1}}
       },"edges":[
         {"from":["first","out"],"to":["sum","a"]},
         {"from":["second","out"],"to":["sum","b"]},
         {"from":["sum","out"],"to":["out","signal"]}
       ]}
      JSON
  end

  describe A::PatchProbe do
    it "compares a live subpatch to its mix on one clock and leaves playback untouched" do
      patch = A::SoundPatch.from_json(layered)
      source = A::PatchSource.new(patch)
      plain = A::PatchSource.new(patch)
      [source, plain].each do |voice|
        voice.trigger("first.hit", at_frame: 4_i64)
        voice.trigger("second.hit", at_frame: 5_i64)
      end
      pcm = render(source, 2).to_a
      mix = source.probe("out", reference: "first", capacity: 4)
      bell = source.reference_probe || raise "Missing reference probe"
      pcm.concat(render(source, 3).to_a)
      expect_raises(ArgumentError) { source.probe("second", reference: "missing") }
      source.probe.should be(mix)
      source.reference_probe.should be(bell)
      pcm.concat(render(source, 3).to_a)
      mix.first_frame.should eq(4)
      bell.first_frame.should eq(4)
      bell[0].should eq({0.5, 0.5})
      mix[0].should eq(bell[0])
      mix[1][0].should eq(bell[1][0] + 0.25)
      source.probe("second")
      source.reference_probe.should be_nil
      pcm.concat(render(source, 2).to_a)
      pcm.should eq(render(plain, 10).to_a)
      bell.first_frame.should eq(4)
      mix.first_frame.should eq(4)
    end

    it "records a terminating trigger beside the audio without inventing a final sample" do
      doc = tree
      doc["nodes"].as_h["stop"] = JSON.parse(%({"type":"trigger"}))
      doc["edges"].as_a << JSON.parse(%({"from":["stop","out"],"to":["out","finish"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      source.trigger("stop", at_frame: 3_i64)
      signal = source.probe("out", reference: "stop", capacity: 3)
      events = source.reference_probe || raise "Missing reference probe"
      source.render(Slice(Float32).new(16), 48000).should eq(3)
      signal.first_frame.should eq(0)
      events.first_frame.should eq(1)
      events.event?.should be_true
      events[2].should eq({1.0, 1.0})
      source.clear_probe
      source.probe.should be_nil
      source.reference_probe.should be_nil
    end

    it "follows live ramps across blocks, wraps and resumes on the correct frame" do
      source = A::PatchSource.new(A::SoundPatch.from_json(tree))
      render(source, 3)
      trace = source.probe("level", capacity: 3)
      source.parameter("level", 0.75, 4)
      render(source, 1)
      render(source, 3)
      trace.sample_rate.should eq(48000)
      trace.size.should eq(3)
      trace.first_frame.should eq(4)
      trace[0].should eq({0.5, 0.5})
      trace[2].should eq({0.75, 0.75})
      expect_raises(IndexError) { trace[3] }
      expect_raises(IndexError) { trace[-1] }
      trace.paused = true
      render(source, 8)
      trace.first_frame.should eq(4)
      trace.paused = false
      render(source, 1)
      trace.first_frame.should eq(15)
      trace.size.should eq(1)
      source.clear_probe
      render(source, 1)
      trace.size.should eq(1)
      source.probe.should be_nil
    end

    it "resolves instance outputs and qualified triggers without changing audio" do
      patch = A::SoundPatch.from_json(layered)
      source = A::PatchSource.new(patch)
      reference = A::PatchSource.new(patch)
      [source, reference].each do |voice|
        voice.trigger("first.hit", at_frame: 1_i64)
        voice.trigger("first.hit", at_frame: 2_i64)
        voice.trigger("second.hit", at_frame: 3_i64)
      end
      events = source.probe("first.hit")
      events.event?.should be_true
      a = render(source, 3)
      events[0].should eq({0.0, 0.0})
      events[1].should eq({1.0, 1.0})
      events[2].should eq({1.0, 1.0})
      instance = source.probe("second")
      instance.event?.should be_false
      b = render(source, 7)
      instance[0].should eq({0.25, 0.25})
      events.size.should eq(3)
      a.to_a.concat(b).should eq(render(reference, 10).to_a)
    end

    it "rejects inactive paths and invalid capacities without displacing the current probe" do
      doc = tree
      doc["nodes"].as_h["unused"] = JSON.parse(%({"type":"sine"}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      trace = source.probe("out", capacity: 1)
      expect_raises(ArgumentError) { source.probe("unused") }
      expect_raises(ArgumentError) { source.probe("missing") }
      expect_raises(ArgumentError) { source.probe("tone", capacity: 0) }
      expect_raises(ArgumentError) { source.probe("tone", capacity: 65537) }
      render(source, 7)
      trace.first_frame.should eq(6)
      trace[0].should eq({0.25, 0.25})
    end
  end

  describe "Reusable patch nodes" do
    it "shares one definition while keeping independent triggers, overrides and voice state" do
      patch = A::SoundPatch.from_json(layered)
      JSON.parse(patch.to_json).should eq(layered)
      patch.program.size.should eq(10)
      game = A::Headless.new
      cue = game.output.play_patch(patch)
      game.output.patch_trigger(cue, "first.hit")
      game.output.patch_trigger(cue, "second.hit", at_frame: 10_i64)
      game.render(10).first.should eq(0.5)
      game.render(10).first.should eq(0.25)
      game.output.patch_parameter(cue, "first.level", 0.125)
      game.output.patch_trigger(cue, "first.hit")
      game.output.patch_trigger(cue, "second.hit")
      game.render(1).first.should eq(0.375)
    ensure
      game.try(&.close)
    end

    it "binds typed controls to parent wires, clamps inputs and leaves other instances independent" do
      doc = layered
      doc["nodes"].as_h["fire"] = JSON.parse(%({"type":"trigger"}))
      doc["nodes"].as_h["gain"] = JSON.parse(%({"type":"parameter","properties":{"maximum":4,"value":2}}))
      doc["edges"].as_a << JSON.parse(%({"from":["fire","out"],"to":["second","hit"]}))
      doc["edges"].as_a << JSON.parse(%({"from":["gain","out"],"to":["second","level"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      expect_raises(ArgumentError) { source.parameter("second.level", 0.5) }
      expect_raises(ArgumentError) { source.trigger("second.hit") }
      source.trigger("fire")
      render(source, 10).first.should eq(1)
      source.parameter("gain", 0.125)
      source.trigger("fire")
      render(source, 10).first.should eq(0.125)
      source.trigger("first.hit")
      render(source, 10).first.should eq(0.5)
      doc["edges"].as_a.last.as_h["from"] = JSON.parse(%(["fire","out"]))
      expect_raises(ArgumentError, /trigger/) { A::SoundPatch.from_json(doc) }
    end

    it "expands nested patches once, preserving the outer lifetime and qualified controls" do
      doc = layered
      doc["subpatches"]["bell"].as_h["patch"] = layered
      doc["nodes"]["first"].as_h.delete("properties")
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      render(source, 600).all?(&.zero?).should be_true
      source.trigger("second.first.hit")
      render(source, 1).first.should eq(0.5)
      source.trigger_state["second.first.hit"][:last_frame].should eq(600)
    end

    it "keeps channel separation and clip cursors independent on overlapping instances" do
      doc = layered
      doc["subpatches"]["bell"]["patch"]["nodes"].as_h["tone"] = JSON.parse(%({"type":"clip","properties":{"clip":"tap.wav"}}))
      clip = A::Sound.new(Slice[1_f32, 0_f32, 0_f32, -1_f32], 48000)
      source = A::PatchSource.new(A::SoundPatch.from_json(doc), {"tap.wav" => clip})
      source.trigger("first.hit")
      source.trigger("second.hit", at_frame: 1_i64)
      render(source, 3).to_a.should eq([0.5, 0, 0.25, -0.5, 0, -0.25])
    end

    it "bounds nesting and checks unused definitions" do
      doc = tree
      A::SoundPatch::MAX_DEPTH.times do
        outer = tree
        outer.as_h["subpatches"] = JSON.parse({x: {patch: doc}}.to_json)
        doc = outer
      end
      A::SoundPatch.from_json(doc)
      doc["subpatches"]["x"]["patch"].as_h["subpatches"] = doc["subpatches"].clone
      expect_raises(ArgumentError, /depth/) { A::SoundPatch.from_json(doc) }
    end

    it "validates missing definitions, overrides, cycles and expansion budgets even off the audible path" do
      doc = layered
      doc["subpatches"].as_h.clear
      expect_raises(ArgumentError, /subpatch/) { A::SoundPatch.from_json(doc) }
      doc = layered
      doc["nodes"]["first"]["properties"].as_h["level"] = JSON::Any.new(4_i64)
      expect_raises(ArgumentError, /first.level/) { A::SoundPatch.from_json(doc) }
      doc = layered
      doc["edges"].as_a << JSON.parse(%({"from":["sum","out"],"to":["second","level"]}))
      expect_raises(ArgumentError, /cycle/) { A::SoundPatch.from_json(doc) }
      doc = layered
      40.times { |i| doc["nodes"].as_h["extra#{i}"] = doc["nodes"]["second"].clone }
      expect_raises(ArgumentError, /limit/) { A::SoundPatch.from_json(doc) }
    end
  end

  describe A::SoundPatch do
    it "fires out of order and adjacent hits on their exact voice frames across render blocks" do
      patch = A::SoundPatch.from_json(trigger_tree)
      source = A::PatchSource.new(patch)
      [10, 3, 4, 10].each { |frame| source.trigger("hit", at_frame: frame.to_i64) }
      game = A::Headless.new
      cue = game.output.play_patch(patch)
      game.output.play_patch(patch) # no triggers on this voice
      [3, 4, 10].each { |frame| game.output.patch_trigger(cue, "hit", at_frame: frame.to_i64) }
      pcm = render(source, 4).to_a + render(source, 13).to_a
      game.render(17).to_a.should eq(pcm)
      pcm.each_slice(2).map(&.first).to_a.each_with_index do |value, i|
        if i.in?(3, 4, 10)
          value.should eq(0.25)
        elsif i < 3 || i == 9 || i >= 15
          value.should eq(0)
        else
          value.should be < 0.25
        end
      end
      source.trigger("hit")
      render(source, 1).first.should eq(0.25)
      expect_raises(ArgumentError, /past/) { source.trigger("hit", at_frame: 2_i64) }
      expect_raises(ArgumentError, /trigger/) { source.trigger("level") }
    ensure
      game.try(&.close)
    end

    it "restarts stereo clip playback after silence and stops a repeating trigger on the beat" do
      doc = trigger_tree
      nodes = doc["nodes"].as_h
      nodes["tone"] = JSON.parse(%({"type":"clip","properties":{"clip":"bell"}}))
      nodes["train"] = JSON.parse(%({"type":"trigger_repeat","properties":{"interval":0.001}}))
      nodes["end"] = JSON.parse(%({"type":"trigger"}))
      doc["edges"].as_a.last.as_h["to"] = JSON.parse(%(["train","start"]))
      doc["edges"].as_a << JSON.parse(%({"from":["end","out"],"to":["train","stop"]}))
      doc["edges"].as_a << JSON.parse(%({"from":["train","out"],"to":["tone","trigger"]}))
      clip = A::Sound.new(Slice[1_f32, -1_f32, 0.5_f32, 0.0_f32], 48000)
      source = A::PatchSource.new(A::SoundPatch.from_json(doc), {"bell" => clip})
      source.trigger("hit", at_frame: 5_i64)
      source.trigger("end", at_frame: 101_i64)
      pcm = render(source, 53).to_a + render(source, 100).to_a
      pcm.each_slice(2).each_with_index do |pair, i|
        expected = case i
                   when 5, 53 then [0.25, -0.25]
                   when 6, 54 then [0.125, 0.0]
                   else            [0.0, 0.0]
                   end
        pair.should eq(expected)
      end
    end

    it "keeps fractional periods, delays each beat and merges coincident events" do
      doc = trigger_tree
      nodes = doc["nodes"].as_h
      nodes["train"] = JSON.parse(%({"type":"trigger_repeat","properties":{"interval":0.0010125}}))
      nodes["later"] = JSON.parse(%({"type":"trigger_delay","properties":{"delay":0.00025}}))
      nodes["either"] = JSON.parse(%({"type":"trigger_merge"}))
      edges = doc["edges"].as_a
      edges.last.as_h["to"] = JSON.parse(%(["either","a"]))
      edges << JSON.parse(%({"from":["train","out"],"to":["later","trigger"]}))
      edges << JSON.parse(%({"from":["later","out"],"to":["either","b"]}))
      edges << JSON.parse(%({"from":["either","out"],"to":["tone","trigger"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      source.trigger("hit", at_frame: 12_i64)
      source.trigger("hit", at_frame: 16_i64)
      pcm = render(source, 240)
      (0...240).select { |i| pcm[2*i] == 0.25 }.should eq([12, 16, 61, 109, 158, 206])
    end

    it "rounds exact half frames to the nearest even frame without accumulating error" do
      doc = trigger_tree
      doc["nodes"].as_h["hit"] = JSON.parse(%({"type":"trigger_repeat","properties":{"interval":0.001953125}}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      # 32,000 / 512 = 62.5 frames per hit.
      pcm = Slice(Float32).new(502)
      source.render(pcm, 32000)
      (0...251).select { |i| pcm[2 * i] == 0.25 }.should eq([0, 62, 125, 188, 250])
    end

    it "rearms and cancels a delayed hit without leaking events into another cue" do
      doc = trigger_tree
      doc["nodes"].as_h["cancel"] = JSON.parse(%({"type":"trigger"}))
      doc["nodes"].as_h["later"] = JSON.parse(%({"type":"trigger_delay","properties":{"delay":0.00025}}))
      edges = doc["edges"].as_a
      edges.last.as_h["to"] = JSON.parse(%(["later","trigger"]))
      edges << JSON.parse(%({"from":["cancel","out"],"to":["later","cancel"]}))
      edges << JSON.parse(%({"from":["later","out"],"to":["tone","trigger"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      [0, 2, 30].each { |frame| source.trigger("hit", at_frame: frame.to_i64) }
      source.trigger("cancel", at_frame: 42_i64)
      pcm = render(source, 60)
      (0...60).select { |i| pcm[2*i] == 0.25 }.should eq([14])
      source.trigger_state["later"].should eq({count: 1_i64, last_frame: 14_i64})
    end

    it "coalesces play and manual hits and bounds the number of scheduled events" do
      doc = trigger_tree
      doc["nodes"]["hit"].as_h["properties"] = JSON.parse(%({"on_play":1}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      A::PatchSource::MAX_HITS.times { |i| source.trigger("hit", at_frame: i.to_i64) }
      source.trigger("hit")
      expect_raises(ArgumentError, /Too many/) { source.trigger("hit", at_frame: 999_i64) }
      render(source, 1).first.should eq(0.25)
      source.trigger_state["hit"][:count].should eq(1)
      source.trigger("hit", at_frame: 999_i64)
    end

    it "rejects signal and event wiring mistakes and constant trigger properties" do
      doc = trigger_tree
      doc["edges"].as_a.last.as_h["from"] = JSON.parse(%(["level","out"]))
      expect_raises(ArgumentError, /trigger/) { A::SoundPatch.from_json(doc) }
      doc = trigger_tree
      doc["edges"].as_a.first.as_h["from"] = JSON.parse(%(["hit","out"]))
      expect_raises(ArgumentError, /trigger/) { A::SoundPatch.from_json(doc) }
      doc = trigger_tree
      doc["nodes"]["tone"]["properties"].as_h["trigger"] = JSON::Any.new(1_i64)
      expect_raises(ArgumentError, /trigger/) { A::SoundPatch.from_json(doc) }
    end

    it "orders dependencies and changes one playing cue without affecting another" do
      patch = A::SoundPatch.from_json(tree)
      game = A::Headless.new
      first = game.output.play_patch(patch)
      second = game.output.play_patch(patch, parameters: {"level" => 0.125})
      game.render(100).first.should eq(0.375)
      game.output.patch_parameter(first, "level", 0.75, frames: 4)
      game.render(4).to_a.should eq([0.5, 0.5, 0.625, 0.625, 0.75, 0.75, 0.875, 0.875])
      game.output.stop(second)
      game.render(376).last.should eq(0.75)
      game.events.should eq([A::CueFinished.new(second, :stopped), A::CueFinished.new(first, :finished)])
    ensure
      game.try(&.close)
    end

    it "rejects a cycle even when the participating nodes are disconnected from the output" do
      doc = tree
      doc["nodes"].as_h["extra"] = JSON.parse(%({"type":"add"}))
      doc["edges"].as_a << JSON.parse(%({"from":["extra","out"],"to":["extra","a"]}))
      expect_raises(ArgumentError, /cycle/) { A::SoundPatch.from_json(doc) }
    end

    it "rejects multiple drivers, invalid ports, output removal and out-of-range controls" do
      doc = tree
      doc["edges"].as_a << doc["edges"][0].clone
      expect_raises(ArgumentError, /Multiple/) { A::SoundPatch.from_json(doc) }
      doc = tree
      doc["edges"][0]["to"].as_a[1] = JSON::Any.new("missing")
      expect_raises(ArgumentError, /input/) { A::SoundPatch.from_json(doc) }
      doc = tree
      doc["nodes"].as_h.delete("out")
      expect_raises(ArgumentError, /output/) { A::SoundPatch.from_json(doc) }
      source = A::PatchSource.new(A::SoundPatch.from_json(tree))
      expect_raises(ArgumentError) { source.parameter("level", 2.0) }
      expect_raises(ArgumentError) { source.parameter("missing", 0.0) }
    end

    it "interpolates a looping stereo clip, even across block boundaries" do
      doc = tree
      doc["nodes"].as_h["tone"] = JSON.parse(%({"type":"clip","properties":{"clip":"hit","loop":1}}))
      patch = A::SoundPatch.from_json(doc)
      expect_raises(ArgumentError, /Missing patch clip/) { A::PatchSource.new(patch) }
      clip = A::Sound.new(Slice[1_f32, -1_f32, 0_f32, 0_f32], 24000)
      source = A::PatchSource.new(patch, {"hit" => clip})
      render(source, 3).to_a.should eq([0.25, -0.25, 0.125, -0.125, 0, 0])
      render(source, 2).to_a.should eq([0.125, -0.125, 0.25, -0.25])
    end

    it "filters a stereo signal and pans it after processing" do
      doc = tree
      doc["nodes"].as_h["filter"] = JSON.parse(%({"type":"low_pass","properties":{"cutoff":500}}))
      doc["nodes"].as_h["balance"] = JSON.parse(%({"type":"pan","properties":{"position":-1}}))
      doc["edges"].as_a[0] = JSON.parse(%({"from":["tone","out"],"to":["filter","signal"]}))
      doc["edges"].as_a << JSON.parse(%({"from":["filter","out"],"to":["balance","signal"]}))
      doc["edges"].as_a << JSON.parse(%({"from":["balance","out"],"to":["out","signal"]}))
      source = A::PatchSource.new(A::SoundPatch.from_json(doc))
      pcm = render(source, 128)
      pcm[0].should be_close(0.25 * (1 - Math.exp(-2 * Math::PI * 500 / 48000)), 0.000001)
      pcm[254].should be_close(0.25, 0.0001)
      128.times { |i| pcm[i * 2 + 1].should eq(0) }
    end

    it "renders every generator and processor consistently for different block sizes" do
      %w[sine triangle pulse noise lfo envelope add multiply mix low_pass high_pass drive pan].each do |type|
        doc = tree
        doc["nodes"].as_h["tone"] = JSON.parse({type: type}.to_json)
        doc.as_h["duration"] = JSON::Any.new(0_i64)
        patch = A::SoundPatch.from_json(doc)
        a = A::PatchSource.new(patch)
        b = A::PatchSource.new(A::SoundPatch.from_json(patch.to_json))
        all = render(a, 512)
        all.all?(&.finite?).should be_true
        all.to_a.should eq(render(b, 137).to_a + render(b, 375).to_a)
        a.finished?.should be_false
      end
    end
  end
end
