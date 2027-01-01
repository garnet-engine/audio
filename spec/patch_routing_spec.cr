require "spec"
require "../src/garnet-audio/plugin"

module PatchRoutingSpec
  alias A = Garnet::Audio

  def self.route(kind, steps = 3, seed = 42)
    JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"seed":#{seed},"nodes":{
        "hit":{"type":"trigger"},
        "reset":{"type":"trigger"},
        "length":{"type":"parameter","properties":{"minimum":1,"maximum":8,"value":#{steps}}},
        "route":{"type":"#{kind}"},
        "out":{"type":"output","properties":{"gain":0.125}}
      },"edges":[
        {"from":["hit","out"],"to":["route","trigger"]},
        {"from":["reset","out"],"to":["route","reset"]},
        {"from":["length","out"],"to":["route","steps"]},
        {"from":["route","out"],"to":["out","signal"]}
      ]}
      JSON
  end

  def self.render(source, frames)
    buffer = Slice(Float32).new(frames * 2)
    count = source.render(buffer, 48000)
    Array.new(count) { |i| buffer[2 * i] }
  end

  def self.hits(source, frames)
    frames.each { |frame| source.trigger("hit", at_frame: frame.to_i64) }
  end

  describe A::SoundPatch do
    it "cycles on adjacent hits, holds the selected step, and resets before a simultaneous hit" do
      source = A::PatchSource.new(A::SoundPatch.from_json(route("trigger_sequence")))
      trace = source.probe("route.done")
      hits(source, [1, 2, 3, 5, 6, 7, 9])
      source.trigger("reset", at_frame: 7_i64)
      source.trigger("reset", at_frame: 8_i64)
      pcm = render(source, 3) + render(source, 1) + render(source, 6)
      pcm.map { |v| v * 8 }.should eq([0, 1, 2, 3, 3, 1, 2, 1, 0, 1])
      trace.event?.should be_true
      (0...10).select { |i| trace[i][0] > 0 }.should eq([3])
      source.trigger_state("route.a").should eq({count: 4_i64, last_frame: 9_i64})
      source.trigger_state("route.c").should eq({count: 1_i64, last_frame: 3_i64})
      source.trigger_state("route.h").try(&.[:count]).should eq(0)
    end

    it "passes the selected pulse downstream on the same frame and rejects a signal on a trigger pin" do
      data = route("trigger_sequence")
      data["edges"].as_a << JSON.parse(%({"from":["route","b"],"to":["out","finish"]}))
      patch = A::SoundPatch.from_json(data)
      source = A::PatchSource.new(patch)
      hits(source, [0, 7])
      render(source, 16).should eq([0.125] * 7)
      source.finished?.should be_true
      data["edges"].as_a.last["from"].as_a[1] = JSON::Any.new("out")
      expect_raises(ArgumentError, /Cannot wire signal/) { A::SoundPatch.from_json(data) }
    end

    it "samples length at the hit, rounds it, and restarts when the length changes" do
      source = A::PatchSource.new(A::SoundPatch.from_json(route("trigger_sequence")))
      hits(source, [0, 1, 3, 4, 5, 6, 7])
      render(source, 2).should eq([0.125, 0.25])
      source.parameter("length", 1.6)
      render(source, 4).should eq([0.25, 0.125, 0.25, 0.125])
      source.parameter("length", 1)
      render(source, 2).should eq([0.125, 0.125])
      source.trigger_state("route.done").try(&.[:count]).should eq(3)
    end

    it "shuffles each choice exactly once per bag without repeating across bags or changing with block size" do
      [1, 2, 5, 8].each do |size|
        patch = A::SoundPatch.from_json(route("trigger_shuffle", size))
        first = A::PatchSource.new(patch)
        second = A::PatchSource.new(patch)
        count = size * 16
        hits(first, 0...count)
        hits(second, 0...count)
        order = render(first, count)
        (render(second, 1) + render(second, 6) + render(second, count - 7)).should eq(order)
        order.each_slice(size) { |bag| bag.sort.should eq((1..size).map { |id| id / 8 }) }
        order.each_cons_pair { |a, b| a.should_not eq(b) } if size > 1
        first.trigger_state("route.done").try(&.[:count]).should eq(16)
        first.trigger_state("route.a").try(&.[:count]).should eq(16)
      end
    end

    it "isolates shuffle streams across sibling instances, noise and different patch seeds" do
      data = JSON.parse(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,
         "subpatches":{"voice":{"patch":#{route("trigger_shuffle", 8).to_json}}},
         "nodes":{
           "left":{"type":"patch:voice"},
           "right":{"type":"patch:voice"},
           "noise":{"type":"noise"},
           "sum":{"type":"add"},
           "mix":{"type":"add"},
           "out":{"type":"output"}
         },"edges":[
           {"from":["left","out"],"to":["sum","a"]},
           {"from":["right","out"],"to":["sum","b"]},
           {"from":["sum","out"],"to":["mix","a"]},
           {"from":["noise","out"],"to":["mix","b"]},
           {"from":["mix","out"],"to":["out","signal"]}
         ]}
        JSON
      order = ->(id : String, sibling : Bool) do
        source = A::PatchSource.new(A::SoundPatch.from_json(data))
        trace = source.probe("#{id}.route")
        32.times do |i|
          source.trigger("#{id}.hit", at_frame: i.to_i64)
          source.trigger("right.hit", at_frame: i.to_i64) if sibling
        end
        render(source, 32)
        Array.new(32) { |i| trace[i][0] }
      end
      reference = order.call("left", false)
      order.call("left", true).should eq(reference)
      order.call("right", false).should_not eq(reference)
      data["edges"].as_a.reject! { |edge| edge["from"][0] == "noise" }
      order.call("left", true).should eq(reference)
      data.as_h["seed"] = JSON::Any.new(Int64::MIN)
      order.call("left", true).should_not eq(reference)
      order.call("left", true).should eq(order.call("left", false))
    end

    it "holds the step index and stops on the final beat identically in a preset and in the game" do
      data = route("trigger_sequence", 4)
      data["edges"].as_a << JSON.parse(%({"from":["route","done"],"to":["out","finish"]}))
      data.as_h["render_presets"] = JSON.parse(<<-JSON)
        {"Run":{"frames":32,"stream_all":false,"parameters":{},"curves":{},"hits":{"hit":[0,3,6,9]}}}
        JSON
      patch = A::SoundPatch.from_json(data)
      source = A::PatchSource.new(patch, preset: "Run")
      expected = render(source, 32)
      expected.should eq([0.125] * 3 + [0.25] * 3 + [0.375] * 3)
      source.trigger_state("route.d").should eq({count: 1_i64, last_frame: 9_i64})
      game = A::Headless.new
      cue = game.output.play_patch(patch)
      [0, 3, 6, 9].each { |frame| game.output.patch_trigger(cue, "hit", at_frame: frame.to_i64) }
      pcm = game.render(4).to_a + game.render(8).to_a
      pcm.each_slice(2).map(&.first).to_a.should eq(expected + [0.0] * 3)
      game.events.should eq([A::CueFinished.new(cue, :finished)])
    ensure
      game.try(&.close)
    end

    it "forwards threshold edges to instance triggers at exact ramp crossings" do
      patch = A::SoundPatch.from_json(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,
         "subpatches":{"voice":{"patch":#{route("trigger_sequence").to_json}}},
         "nodes":{
           "level":{"type":"parameter","properties":{"value":0}},
           "gate":{"type":"threshold","properties":{"threshold":0.5,"hysteresis":0.25}},
           "child":{"type":"patch:voice"},
           "out":{"type":"output","properties":{"gain":1}}
         },"edges":[
           {"from":["level","out"],"to":["gate","signal"]},
           {"from":["gate","rise"],"to":["child","hit"]},
           {"from":["gate","fall"],"to":["child","reset"]},
           {"from":["child","out"],"to":["out","signal"]}
         ]}
        JSON
      source = A::PatchSource.new(patch)
      source.parameter("level", 1, 8)
      render(source, 8).should eq([0.0] * 3 + [0.125] * 5)
      source.parameter("level", 0, 8)
      render(source, 8).should eq([0.125] * 6 + [0.0] * 2)
      source.trigger_state("child.route.a").should eq({count: 1_i64, last_frame: 3_i64})
      source.trigger_state("child.reset").should eq({count: 1_i64, last_frame: 14_i64})
    end

    it "uses hysteresis to avoid repeated edges and routes hits using the current frame's gate" do
      patch = A::SoundPatch.from_json(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,"nodes":{
          "level":{"type":"parameter"},
          "gate":{"type":"threshold","properties":{"threshold":0.5,"hysteresis":0.125}},
          "hit":{"type":"trigger"},
          "branch":{"type":"trigger_branch"},
          "out":{"type":"output","properties":{"gain":1}}
        },"edges":[
          {"from":["level","out"],"to":["gate","signal"]},
          {"from":["gate","out"],"to":["branch","condition"]},
          {"from":["hit","out"],"to":["branch","trigger"]},
          {"from":["branch","out"],"to":["out","signal"]}
        ]}
        JSON
      source = A::PatchSource.new(patch)
      hits(source, [0, 1, 3, 5, 6])
      trace = source.probe("branch.yes")
      values = [0.5, 0.49, 0.375, 0.374, 0.51, 0.45, 0.2]
      held = values.map do |v|
        source.parameter("level", v)
        render(source, 1).first
      end
      held.should eq([1, 1, 1, 0, 0, 1, 0])
      (0...7).select { |i| trace[i][0] > 0 }.should eq([0, 1, 5])
      source.trigger_state("gate.rise").should eq({count: 2_i64, last_frame: 4_i64})
      source.trigger_state("gate.fall").should eq({count: 2_i64, last_frame: 6_i64})
      source.trigger_state("branch.no").should eq({count: 2_i64, last_frame: 6_i64})
    end
  end
end
