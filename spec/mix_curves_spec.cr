require "spec"
require "../src/garnet-audio/plugin"

module MixCurvesSpec
  alias A = Garnet::Audio

  MIX = <<-JSON
    {"version":1,"buses":[{"name":"hall"},{"name":"sfx","gain":0,
      "sends":[{"target":"hall","gain":0,"pre_fader":true}],
      "effects":[{"type":"volume","params":{"gain":1}}]}],
     "snapshots":{"dry":{"name":"dry","bus_gains":{"sfx":0}},
       "wet":{"name":"wet","bus_gains":{"sfx":1},"gain_curves":{"sfx":{"early":0,"late":0}},
         "sends":[{"bus":"sfx","target":"hall","gain":1,"curve":{"early":1,"late":1}}],
         "inserts":[{"bus":"sfx","index":0,"type":"volume","param":"gain","value":0,
                     "curve":{"early":0.2,"late":0.4}}]}},
     "parameters":{"amount":{"from":"dry","to":"wet","transition_ms":10,"curve":"ease_in"}}}
    JSON

  def self.render(blocks)
    config = A::MixerConfig.from_json(A::MixerConfig.from_json(MIX).to_json)
    output = A::Output.new(mixer_config: config)
    player = A::Headless.new(output)
    output.play(A::Sound.new(Slice(Float32).new(2048, 0.5_f32)))
    output.mix_parameter("amount", 1.0)
    samples = [] of Float32
    blocks.each { |size| samples.concat(player.render(size).to_a) }
    samples
  end

  describe "snapshot control curves" do
    it "renders independent fader, send and insert curves identically across block splits" do
      samples = MixCurvesSpec.render([481])
      samples.should eq(MixCurvesSpec.render([17, 139, 84, 240, 1]))
      samples[0].should eq(0)
      # At 25% the dry and wet gains follow t^3 and 1-(1-t)^3.
      samples[240].should be_close(0.5 * (0.25**3 + 1 - 0.75**3) * (1 - 0.15625), 1e-6)
      samples[480].should be_close(0.5 * (0.125 + 0.875) * (1 - 0.35), 1e-6)
      samples[960].should eq(0)
    end

    it "blends shapes by weight, using the parameter easing for the unshaped fraction" do
      config = A::MixerConfig.from_json(MIX)
      tween = config.parameters["amount"].tween
      mixed = config.parameter_snapshot("amount", 0.75)
      mixed.bus_gains["sfx"].should eq(0.75_f32)
      mixed.tween_for("sfx", tween).easing.apply(0.5).should be_close(0.75 * 0.125 + 0.25 * 0.25, 1e-9)
      mixed.tween_for("master", tween).should eq(tween)
      A::MixerSnapshot.from_json_any(mixed.to_json_any).curves.should eq(mixed.curves)
      config.snapshots["dry"].curves["sfx"] = A::MixCurve.new(1.0, 1.0)
      both = config.blend({"dry" => 1.0, "wet" => 3.0})
      both.tween_for("sfx", tween).easing.apply(0.5).should be_close(0.75 * 0.125 + 0.25 * 0.875, 1e-9)
    end

    it "preserves delayed starts and detaches queued curves from asset edits" do
      config = A::MixerConfig.from_json(MIX)
      output = A::Output.new(mixer_config: config)
      player = A::Headless.new(output)
      output.play(A::Sound.new(Slice(Float32).new(2048, 0.5_f32)))
      snapshot = A::MixerSnapshot.new("quiet", {"sfx" => 1_f32})
      snapshot.curves["sfx"] = A::MixCurve.new(0.0, 0.0)
      output.apply_snapshot(snapshot, A::Tween.linear(0.01, A::StartTime.delay(0.001)))
      snapshot.curves.clear
      samples = player.render(529)
      samples[96].should eq(0.0)
      samples[576].should be_close(0.0625, 1e-6)
      samples[1056].should be_close(0.5, 1e-6)
    end

    it "rejects malformed curves, missing controls and nonfinite handles" do
      expect_raises(ArgumentError) { A::MixCurve.new(Float64::NAN, 0.0) }
      expect_raises(ArgumentError) { A::MixCurve.new(0.0, 1.0, 1.5) }
      expect_raises(ArgumentError) { A::MixerConfig.from_json(MIX.sub(%("early":0,), "")) }
      expect_raises(ArgumentError) { A::MixerConfig.from_json(MIX.sub(%("late":1), %("late":-1))) }
      expect_raises(ArgumentError) { A::MixerConfig.from_json(MIX.sub(%("early":0.2), %("early":null))) }
      expect_raises(ArgumentError) { A::MixerConfig.from_json(MIX.sub(%("gain_curves":{"sfx"), %("gain_curves":{"lost"))) }
      snap = A::MixerSnapshot.new("empty", {} of String => Float32)
      snap.curves[A::SendTarget.new("sfx", "hall")] = A::MixCurve.new(0.3, 0.7)
      expect_raises(ArgumentError) { A::MixerConfig.new(snapshots: {"empty" => snap}) }
    end
  end
end
