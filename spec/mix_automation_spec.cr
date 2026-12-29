require "spec"
require "../src/garnet-audio/plugin"

module MixAutomationSpec
  alias A = Garnet::Audio

  def self.config
    A::MixerConfig.from_json(<<-JSON)
      {"version":1, "buses":[
        {"name":"music","gain":0.8,"duck":{"source":"dialogue","depth_db":12,"threshold_db":-30,"attack_ms":0,"release_ms":0}},
        {"name":"dialogue"}, {"name":"sfx","gain":0.5}],
       "snapshots":{"calm":{"name":"calm","bus_gains":{"music":0.6,"sfx":1}},
                    "battle":{"name":"battle","bus_gains":{"music":0.2}}},
       "parameters":{"danger":{"from":"calm","to":"battle","transition_ms":10}}}
      JSON
  end

  def self.tone(frames, gain = 0.5_f32)
    A::Sound.new(Slice(Float32).new(frames * 2, gain))
  end

  describe A::MixerConfig do
    it "moves a pre-fader send and insert with one curved transition in game audio" do
      config = A::MixerConfig.from_json(<<-JSON)
        {"version":1,"buses":[{"name":"return"},{"name":"sfx","gain":0,
         "sends":[{"target":"return","pre_fader":true,"gain":0}],
         "effects":[{"type":"volume","params":{"gain":1}}]}],
         "snapshots":{"dry":{"name":"dry","bus_gains":{}},
                      "wet":{"name":"wet","bus_gains":{},
                        "sends":[{"bus":"sfx","target":"return","gain":1}],
                        "inserts":[{"bus":"sfx","index":0,"type":"volume","param":"gain","value":0.5}]}},
         "parameters":{"water":{"from":"dry","to":"wet","transition_ms":10,"curve":"ease_in"}}}
        JSON
      output = A::Output.new(mixer_config: A::MixerConfig.from_json(config.to_json))
      player = A::Headless.new(output)
      output.play(MixAutomationSpec.tone(2048))
      output.mix_parameter("water", 1)
      player.render(240).first.should eq(0)
      player.render(240).first.should be_close(0.5 * 0.25 * 0.875, 1e-6)
      player.render(1).first.should be_close(0.25, 1e-6)
      output.blend_snapshots({"dry" => 1.0, "wet" => 1.0}, A::Tween.instant)
      player.render(1).first.should be_close(0.5 * 0.5 * 0.75, 1e-6)
    ensure
      player.try(&.engine.mixer.close)
    end

    it "captures every live insert dial, including defaults and master controls, and rejects bad targets" do
      rack = A::EffectConfig::CONTROLS.keys.map { |kind| A::EffectConfig.new(kind) }
      config = A::MixerConfig.new(master_effects: rack)
      snap = config.capture_snapshot("All")
      snap.inserts.size.should eq(43)
      mixer = A::Mixer.new
      buses = config.apply_to(mixer)
      mixer.apply_snapshot(snap, buses, A::Tween.instant)
      snap.inserts.each do |key, value|
        mixer.effects(mixer.master)[key.index].control_value(key.param).should be_close(value, 1e-6)
      end
      broken = snap.detached
      broken.inserts[A::InsertTarget.new("master", -1, "reverb", "mix")] = 0.1
      expect_raises(ArgumentError) { config.validate_controls(broken) }
      broken = snap.detached
      broken.inserts[A::InsertTarget.new("master", 0, "reverb", "mix")] = 1.1
      expect_raises(ArgumentError) { config.validate_controls(broken) }
      expect_raises(ArgumentError) { A::MixParameter.new("a", "b", curve: "bounce") }
    ensure
      mixer.try(&.close)
    end

    it "preserves insert state and renders identical ramps across arbitrary block boundaries" do
      config = A::MixerConfig.new(master_effects: [A::EffectConfig.new("delay", {"delay_seconds" => JSON::Any.new(0.001), "mix" => JSON::Any.new(0.0)})])
      renders = [[160], [3, 24, 35, 1, 97]].map do |blocks|
        mixer = A::Mixer.new
        buses = config.apply_to(mixer)
        mixer.play(MixAutomationSpec.tone(1))
        mixer.render(Slice(Float32).new(2, 0_f32))
        wet = config.capture_snapshot("Wet")
        wet.inserts[A::InsertTarget.new("master", 0, "delay", "mix")] = 1.0
        mixer.apply_snapshot(wet, buses, A::Tween.linear(0.002))
        samples = Slice(Float32).new(320, 0_f32)
        pos = 0
        blocks.each do |size|
          mixer.render(samples[pos, size * 2])
          pos += size * 2
        end
        mixer.close
        samples
      end
      renders.first.should eq(renders.last)
      renders.first[94].should be_close(0.5 * 47 / 96, 1e-6)
    end

    it "normalizes snapshot weights and fills missing values from the authored base mix" do
      config = A::MixerConfig.from_json(MixAutomationSpec.config.to_json)
      mixed = config.blend({"calm" => 1.0, "battle" => 3.0})
      mixed.bus_gains["music"].should be_close(0.3, 1e-6)
      mixed.bus_gains["sfx"].should be_close(0.625, 1e-6)
      mixed.bus_gains.has_key?("dialogue").should be_false
      config.parameter_snapshot("danger", 0.75).bus_gains.should eq(mixed.bus_gains)
      expect_raises(ArgumentError) { config.blend({"battle" => 0.0}) }
      expect_raises(ArgumentError) { config.blend({"calm" => -1.0}) }
      expect_raises(ArgumentError) { config.blend({"missing" => 1.0}) }
      expect_raises(ArgumentError) { config.parameter_snapshot("danger", Float64::NAN) }
      expect_raises(ArgumentError) { A::MixerConfig.from_json(config.to_json.sub(%("to": "battle"), %("to": "missing"))) }
    end

    it "routes an authored mix through game Output including sfx and parameter ramps" do
      config = MixAutomationSpec.config
      output = A::Output.new(mixer_config: config)
      headless = A::Headless.new(output)
      output.play(MixAutomationSpec.tone(4000))
      headless.render(10).first.should be_close(0.25, 1e-5)
      output.mix_parameter("danger", 0.0)
      headless.render(240)
      headless.render(240).first.should be_close(0.375, 1e-4)
      headless.render(2).first.should be_close(0.5, 1e-5)
      output.blend_snapshots({"calm" => 1.0, "battle" => 1.0}, A::Tween.instant)
      headless.render(1).first.should be_close(0.375, 1e-5)
      expect_raises(ArgumentError) { output.mix_parameter("unknown", 1.0) }
      expect_raises(ArgumentError) { output.mix_parameter("danger", 1.01) }
      headless.events.should be_empty
    end

    it "isolates nested DSP settings from edits after the output takes ownership" do
      params = {"gain" => JSON::Any.new(0.5)}
      insert = A::EffectConfig.new("volume", params)
      output = A::Output.new(mixer_config: A::MixerConfig.new(master_effects: [insert]))
      params["gain"] = JSON::Any.new(0.125)
      copy = output.mixer_config || fail "Expected a mixer config"
      copy.master_effects.first.params["gain"] = JSON::Any.new(0.25)
      original = output.mixer_config || fail "Expected the original mixer"
      original.master_effects.first.params["gain"].as_f.should eq(0.5)
    end

    it "maps the game plugin to authored parents and automates a named bus on its mixer" do
      world = Garnet::World.new
      config = A::MixerConfig.new(buses: [A::BusConfig.new("room", gain: 0.5_f32), A::BusConfig.new("effects", "room")])
      plugin = A::Plugin.new(device: false, mixer_config: config)
      config.buses.clear
      world.add_plugin(plugin)
      output = world.resource(A::Output)
      output.play(MixAutomationSpec.tone(4096))
      world.frame(0.01_f32)
      headless = plugin.headless || fail "No offline mixer"
      headless.last.first.should be_close(0.25, 1e-5)
      output.apply_snapshot(A::MixerSnapshot.new("outside", {"room" => 0.2_f32}))
      world.frame(0.01_f32)
      headless.last.first.should be_close(0.1, 1e-5)
      headless.engine.mixer.gain(headless.engine.bus("room")).should eq(0.2_f32)
    ensure
      world.try(&.close)
    end

    it "rejects unknown detectors before building the plugin and validates snapshot endpoints" do
      config = A::MixerConfig.new(buses: [A::BusConfig.new("music", duck: A::DuckConfig.new("missing"))])
      expect_raises(ArgumentError, /missing sidechain/) { A::Plugin.new(mixer_config: config) }
      expect_raises(ArgumentError) { A::MixParameter.new("a", "b", -1.0) }
      expect_raises(ArgumentError) { A::MixerConfig.new(parameters: {"dry" => A::MixParameter.new("a", "a")}) }
    end

    it "ducks on the current post-fader key samples without mixing the key into the target" do
      mixer = A::Mixer.new
      buses = MixAutomationSpec.config.apply_to(mixer)
      music, dialogue = buses["music"], buses["dialogue"]
      mixer.play(MixAutomationSpec.tone(30), music)
      mixer.play(MixAutomationSpec.tone(5, 0.1_f32), dialogue, at: 2_u64)
      samples = Slice(Float32).new(20, 0_f32)
      mixer.render(samples)
      samples[2].should be_close(0.4, 1e-5)
      samples[4].should be_close(0.1 + 0.4 * 10.0**(-12.0 / 20.0), 1e-5)
      samples[14].should be_close(0.4, 1e-5)
      mixer.play(MixAutomationSpec.tone(12), dialogue)
      mixer.gain(dialogue, 0)
      mixer.render(samples)
      mixer.duck_gain(music).should eq(1_f32)
      samples.first.should be_close(0.4, 1e-5)
    end

    it "orders detector dependencies, rejects mixed feedback cycles and releases smoothing across blocks" do
      mixer = A::Mixer.new
      key = mixer.bus
      bed = mixer.bus
      mixer.set_duck(bed, key, A::DuckConfig.new("key", attack_ms: 1.0, release_ms: 2.0))
      expect_raises(ArgumentError) { mixer.add_send(bed, key) }
      expect_raises(ArgumentError) { mixer.set_duck(key, bed, A::DuckConfig.new("bed")) }
      expect_raises(ArgumentError) { mixer.set_duck(bed, mixer.master, A::DuckConfig.new("master")) }
      mixer.play(MixAutomationSpec.tone(48), key)
      block = Slice(Float32).new(96, 0_f32)
      mixer.render(block)
      reduced = mixer.duck_gain(bed)
      reduced.should be < 1
      mixer.render(block)
      mixer.duck_gain(bed).should be > reduced
      mixer.duck_gain(bed).should be < 1
      mixer.clear_duck(bed)
      mixer.duck_gain(bed).should eq(1)
      mixer.add_send(bed, key)
      expect_raises(ArgumentError) { A::DuckConfig.new("key", depth_db: -1.0) }
    end
  end
end
