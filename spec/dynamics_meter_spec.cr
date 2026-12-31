require "spec"
require "../src/garnet-audio/plugin"

module DynamicsMeterSpec
  alias A = Garnet::Audio

  describe A::DynamicsEffect do
    it "predicts settled output across hard and soft knees, including makeup and limiter slopes" do
      effects = [
        A::Compressor.new(-18.0, 3.0, makeup_db: 4.0),
        A::LookaheadCompressor.new(-18, 3, knee_db: 8, makeup_db: 4),
        A::Compressor.limiter(ceiling_db: -12.0),
        A::LookaheadCompressor.limiter(ceiling_db: -12, knee_db: 4),
      ]
      effects.each do |effect|
        {-36, -22, -18, -16, -14, -12, -6, 0}.each do |level|
          effect.reset
          samples = Slice(Float32).new(9600, (10.0 ** (level / 20.0)).to_f32)
          effect.process(samples, 48000)
          effect.output_db(level).should be_close(20 * Math.log10(samples.last), 0.002)
        end
        effect.bypassed = true
        effect.output_db(-1).should eq(-1)
        expect_raises(ArgumentError) { effect.output_db(Float64::NAN) }
      end
    end

    it "meters stereo input, actual output and positive reduction independently of makeup" do
      {A::Compressor.new(-18.0, 3.0, makeup_db: 4.0), A::LookaheadCompressor.new(-18, 3, makeup_db: 4)}.each do |effect|
        samples = Slice(Float32).new(9600) { |i| i.even? ? 0.25_f32 : -1_f32 }
        effect.process(samples, 48000)
        meter = effect.dynamics_meter
        meter.input_peak.should eq(1)
        meter.output_peak.should eq(samples.max_of(&.abs))
        meter.reduction_db.should be_close(12, 0.002)
        effect.bypassed = true
        effect.process(Slice[0.25_f32, -0.75_f32], 48000)
        effect.dynamics_meter.should eq(A::DynamicsMeter.new(0.75_f32, 0.75_f32, 0.0))
        effect.reset
        effect.dynamics_meter.should eq(A::DynamicsMeter.new)
      end
    end

    it "preserves the first segment when a scheduled pattern splits a render" do
      mixer = A::Mixer.new
      limiter = A::LookaheadCompressor.limiter(ceiling_db: -12, release_ms: 1, lookahead_ms: 0)
      mixer.add_effect(mixer.master, limiter)
      mixer.play(A::Sound.new(Slice(Float32).new(256, 1_f32)))
      bank = A::SfxBank.new({"tap" => A::SfxGroup.new("tap", [A::VariationEntry.new("tick")])})
      sounds = {"tick" => A::Sound.new(Slice(Float32).new(256, 0.1_f32))}
      A::SfxBankPlayer.new(bank, sounds, mixer).start_pattern("tap", A::BankPattern.new(count: 1, delay: 0.02))
      mixer.render(Slice(Float32).new(4096))
      limiter.dynamics_meter.input_peak.should eq(1)
      limiter.dynamics_meter.reduction_db.should be > 11.0
      limiter.gain_reduction_db.abs.should be < 0.01
    ensure
      mixer.try(&.close)
    end

    it "keeps early peaks across per-sample automation and clears them on the next render" do
      config = A::MixerConfig.from_json(%({"version":1,"master_effects":[{"type":"compressor","params":{"attack_ms":0.1,"release_ms":1}}]}))
      mixer = A::Mixer.new
      buses = config.apply_to(mixer)
      compressor = mixer.effects(mixer.master).first.as(A::Compressor)
      target = config.capture_snapshot("Fade")
      target.inserts[A::InsertTarget.new("master", 0, "compressor", "ratio")] = 6.0
      mixer.apply_snapshot(target, buses, A::Tween.linear(0.1))
      mixer.play(A::Sound.new(Slice(Float32).new(256, 1_f32)))
      block = Slice(Float32).new(4096, 0_f32)
      mixer.render(block)
      compressor.dynamics_meter.input_peak.should eq(1)
      compressor.dynamics_meter.output_peak.should eq(block.max)
      compressor.dynamics_meter.reduction_db.should be > 8.0
      mixer.render(block)
      compressor.dynamics_meter.should eq(A::DynamicsMeter.new)
    ensure
      mixer.try(&.close)
    end
  end
end
