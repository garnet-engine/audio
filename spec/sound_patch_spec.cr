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

  describe A::SoundPatch do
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
