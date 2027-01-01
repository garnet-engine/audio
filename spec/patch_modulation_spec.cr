require "spec"
require "../src/garnet-audio/plugin"

module PatchModulationSpec
  alias A = Garnet::Audio

  def self.build(kind, properties, input = "signal")
    data = JSON.parse(<<-JSON)
      {"format":"garnet-sound-patch-v1","version":1,"nodes":{
        "control":{"type":"parameter","properties":{"value":0,"minimum":-20000,"maximum":20000}},
        "shape":{"type":"#{kind}","properties":#{properties.to_json}},
        "out":{"type":"output","properties":{"gain":1}}
      },"edges":[
        {"from":["control","out"],"to":["shape","#{input}"]},
        {"from":["shape","out"],"to":["out","signal"]}
      ]}
      JSON
    A::PatchSource.new(A::SoundPatch.from_json(data))
  end

  def self.read(source, values)
    trace = source.probe("shape")
    buffer = Slice(Float32).new(2)
    values.each do |value|
      source.parameter("control", value)
      source.render(buffer, 48000).should eq(1)
    end
    Array.new(values.size) { |i| trace[i][0] }
  end

  describe A::SoundPatch do
    it "holds both channels from the first frame and resamples on adjacent trigger frames" do
      patch = A::SoundPatch.from_json(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,"nodes":{
          "level":{"type":"parameter","properties":{"value":0}},
          "pan":{"type":"pan","properties":{"position":0.5}},
          "clock":{"type":"trigger"},
          "hold":{"type":"sample_hold"},
          "out":{"type":"output","properties":{"gain":1}}
        },"edges":[
          {"from":["level","out"],"to":["pan","signal"]},
          {"from":["pan","out"],"to":["hold","signal"]},
          {"from":["clock","out"],"to":["hold","trigger"]},
          {"from":["hold","out"],"to":["out","signal"]}
        ]}
        JSON
      game = A::Headless.new
      cue = game.output.play_patch(patch)
      game.output.patch_parameter(cue, "level", 0.5, frames: 8)
      [3, 4].each { |frame| game.output.patch_trigger(cue, "clock", at_frame: frame.to_i64) }
      pcm = game.render(3).to_a + game.render(1).to_a + game.render(4).to_a
      pcm.should eq([0.03125, 0.0625] * 3 + [0.125, 0.25] + [0.15625, 0.3125] * 4)
      source = A::PatchSource.new(patch)
      source.parameter("level", 0.5, 8)
      [3, 4].each { |frame| source.trigger("clock", at_frame: frame.to_i64) }
      buffer = Slice(Float32).new(16)
      source.render(buffer, 48000)
      buffer.to_a.should eq(pcm)
    ensure
      game.try(&.close)
    end

    it "drives a stepped pitch and a continuous decibel fade from the same parameter" do
      patch = A::SoundPatch.from_json(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,"nodes":{
          "intensity":{"type":"parameter","properties":{"value":0}},
          "pitch":{"type":"map_range","properties":{"output_min":57,"output_max":69}},
          "snap":{"type":"quantize"},
          "hz":{"type":"note_to_frequency"},
          "tone":{"type":"sine"},
          "level":{"type":"map_range","properties":{"output_min":-36,"output_max":-6}},
          "gain":{"type":"db_to_gain"},
          "out":{"type":"output"}
        },"edges":[
          {"from":["intensity","out"],"to":["pitch","signal"]},
          {"from":["pitch","out"],"to":["snap","signal"]},
          {"from":["snap","out"],"to":["hz","note"]},
          {"from":["hz","out"],"to":["tone","frequency"]},
          {"from":["tone","out"],"to":["out","signal"]},
          {"from":["intensity","out"],"to":["level","signal"]},
          {"from":["level","out"],"to":["gain","decibels"]},
          {"from":["gain","out"],"to":["out","gain"]}
        ]}
        JSON
      source = A::PatchSource.new(patch)
      trace = source.probe("hz")
      source.render(Slice(Float32).new(2), 48000)
      trace[0][0].should eq(220)
      source.parameter("intensity", 1, 32)
      pcm = Slice(Float32).new(64)
      source.render(pcm, 48000)
      phase = 220.0 / 48000
      1.upto(32) do |frame|
        intensity = frame / 32.0
        note = (57 + intensity * 12).round
        frequency = 220 * 2.0 ** ((note - 57) / 12)
        trace[frame][0].should be_close(frequency, 1e-8)
        gain = 10.0 ** ((-36 + intensity * 30) / 20)
        pcm[(frame - 1) * 2].should be_close(Math.sin(2 * Math::PI * phase) * gain, 1e-6)
        phase += frequency / 48000
      end
    end

    it "maps reversed input and output ranges, bends the response and clips overtravel" do
      source = build("map_range", {input_min: 100, input_max: 0, output_min: 4, output_max: -4, curve: 2})
      read(source, [200, 100, 50, 0, -10]).should eq([4, 4, 2, -4, -4])
      flat = build("map_range", {input_min: 1, input_max: 1, output_min: -3})
      read(flat, [0, 1, 2]).should eq([-3, -3, -3])
    end

    it "snaps around an offset on either side of zero and supports bypass" do
      read(build("quantize", {step: 2, origin: 1}), [-2.8, -0.4, 1, 4.3]).should eq([-3, -1, 1, 5])
      read(build("quantize", {step: 1}), [57.5, 58.5, 59.5]).should eq([58, 58, 60])
      read(build("quantize", {step: 0}), [0.123]).should eq([0.123])
    end

    it "converts fractional MIDI notes, pitch intervals and decibels with bounded inputs" do
      notes = read(build("note_to_frequency", {tuning: 432}, "note"), [57, 69, 69.5, 81])
      notes[0].should eq(216)
      notes[1].should eq(432)
      notes[2].should be_close(444.658, 0.001)
      notes[3].should eq(864)
      pitches = build("semitones_to_ratio", {semitones: 0}, "semitones")
      read(pitches, [-20000, -12, 0, 12, 20000]).should eq([0.0625, 0.5, 1, 2, 16])
      gains = read(build("db_to_gain", {decibels: 0}, "decibels"), [-120, -20, 0, 20000])
      gains[0].should eq(0)
      gains[1].should be_close(0.1, 1e-7)
      gains[2].should eq(1)
      gains[3].should be_close(15.848932, 1e-6)
    end

    it "smooths independent rise and fall times in seconds over arbitrary render boundaries" do
      [8000, 48000].each do |rate|
        source = build("smooth", {rise: 0.01, fall: 0.02})
        trace = source.probe("shape")
        source.parameter("control", 1)
        source.render(Slice(Float32).new(2), rate)
        trace[0].should eq({1, 1})
        source.parameter("control", 0)
        frames = rate // 50
        source.render(Slice(Float32).new(6), rate)
        source.render(Slice(Float32).new(2 * (frames - 3)), rate)
        trace[frames][0].should be_close(Math.exp(-1), 1e-8)
        source.parameter("control", 1)
        source.render(Slice(Float32).new(frames), rate)
        trace[frames + frames // 2][0].should be_close(1 - (1 - Math.exp(-1)) * Math.exp(-1), 1e-8)
      end
      read(build("smooth", {rise: 0, fall: 0}), [1, 0, 1]).should eq([1, 0, 1])
    end
  end
end
