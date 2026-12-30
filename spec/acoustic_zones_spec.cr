require "spec"
require "../src/garnet-audio/plugin"

module AcousticSpec
  alias A = Garnet::Audio

  def self.config
    A::MixerConfig.from_json(<<-JSON)
      {"version":1,"buses":[{"name":"sfx","effects":[{"type":"volume","params":{"gain":1}}]}],
       "snapshots":{"outside":{"name":"outside","bus_gains":{}},
                    "hall":{"name":"hall","bus_gains":{"sfx":0.5}},
                    "water":{"name":"water","bus_gains":{"sfx":0.25},
                      "inserts":[{"bus":"sfx","index":0,"type":"volume","param":"gain","value":0.5}]}},
       "acoustics":{"outside":"outside","transition_ms":10,"zones":{
         "room":{"snapshot":"hall","center":[0,0,0],"half_size":[10,4,3],"fade":2},
         "pool":{"snapshot":"water","center":[0,0,0],"radius":4,"fade":2,"priority":1}}}}
      JSON
  end

  def self.listener(x, y = 0, z = 0)
    A::Listener.new(A::Position.new(x, y, z), A::Position.new(1, 0, 0))
  end

  describe A::AcousticMap do
    it "round trips, feathers each face, and lets a pool override the room gradually" do
      config = A::MixerConfig.from_json(AcousticSpec.config.to_json)
      map = config.acoustics || fail "Missing acoustic map"
      map.weights([AcousticSpec.listener(9)])["hall"].should eq(0.5)
      map.weights([AcousticSpec.listener(6, 3)])["hall"].should eq(0.5)
      map.weights([AcousticSpec.listener(6, 0, 3)])["outside"].should eq(1)
      map.weights([AcousticSpec.listener(3)]).should eq({"outside" => 0.0, "hall" => 0.5, "water" => 0.5})
      map.weights([AcousticSpec.listener(0), AcousticSpec.listener(15)])["water"].should eq(0.5)
      map.weights([] of A::Listener)["outside"].should eq(1)
    end

    it "normalizes equal-priority overlaps, including repeated snapshots" do
      data = AcousticSpec.config.to_json_any
      zones = data["acoustics"]["zones"].as_h
      zones["pool"].as_h.delete("priority")
      zones["pool2"] = zones["pool"].clone
      map = A::MixerConfig.from_json(data).acoustics || fail "Missing acoustic map"
      map.weights([AcousticSpec.listener(0)])["water"].should be_close(2.0 / 3, 1e-8)
    end

    it "rejects missing references, invalid geometry, and ambiguous shapes" do
      {"snapshot" => %("unknown"), "center" => "[1,2]", "radius" => "0", "fade" => "5", "half_size" => "[2,3,4]"}.each do |key, value|
        data = AcousticSpec.config.to_json_any
        data["acoustics"]["zones"]["pool"].as_h[key] = JSON.parse(value)
        expect_raises(ArgumentError) { A::MixerConfig.from_json(data) }
      end
    end

    it "does not restart stationary ramps and restores gains and inserts on exit" do
      config = AcousticSpec.config
      output = A::Output.new(mixer_config: config)
      player = A::Headless.new(output)
      output.play(A::Sound.new(Slice(Float32).new(8192, 0.5_f32)))
      output.listeners = {AcousticSpec.listener(0)}
      player.render(240).first.should eq(0.5)
      output.listeners = {AcousticSpec.listener(1)}
      player.render(240).first.should be_close(0.5 * 0.625 * 0.75, 1e-6)
      player.render(1).first.should be_close(0.0625, 1e-6)
      output.listeners = {AcousticSpec.listener(6)}
      player.render(480)
      player.render(1).first.should be_close(0.25, 1e-6)
      output.listeners = [] of A::Listener
      player.render(480)
      player.render(1).first.should be_close(0.5, 1e-6)
    ensure
      player.try(&.close)
    end

    it "matches direct playback through an interrupted zone transition" do
      config = AcousticSpec.config
      output = A::Output.new(mixer_config: config)
      game = A::Headless.new(output)
      mixer = A::Mixer.new
      buses = config.apply_to(mixer)
      spatial = A::SpatialMixer.new(mixer)
      spatial.bind_acoustics(config, buses)
      tone = A::Sound.new(Slice(Float32).new(8192, 0.5_f32))
      output.play(tone)
      mixer.play(tone, bus: buses["sfx"])
      {15, 9, 5, 3, 0, -3, -10}.each do |x|
        listeners = [AcousticSpec.listener(x)]
        spatial.listeners = listeners
        output.listeners = listeners
        samples = Slice(Float32).new(502)
        mixer.render(samples)
        samples.should eq(game.render(251))
      end
    ensure
      game.try(&.close)
      mixer.try(&.close)
    end

    it "loads authored falloff files through the default importer" do
      profile = A::Falloff.new(0.25)
      source = Garnet::Content::MemorySource.new(profile.to_json_any.to_json.to_slice)
      importer = Garnet::Content::Importer.default?("falloff") || fail "Missing falloff importer"
      importer.claims?("room.falloff.json", "").should be_true
      A::Falloff.load(source).should eq(profile)
    end
  end
end
