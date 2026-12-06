require "spec"
require "../src/garnet-audio/plugin"

private def sine_buffer(frames : Int32, freq : Float64, sample_rate : Int32 = 48_000, amp : Float32 = 0.8_f32) : Slice(Float32)
  buf = Slice(Float32).new(frames * 2, 0_f32)
  frames.times do |idx|
    val = (::Math.sin(2.0 * ::Math::PI * freq * idx.to_f64 / sample_rate.to_f64) * amp.to_f64).to_f32
    buf[idx * 2] = val
    buf[idx * 2 + 1] = val
  end
  buf
end

private def rms_of(buf : Slice(Float32)) : Float64
  sum = 0.0
  buf.each { |sample| sum += sample.to_f64 * sample.to_f64 }
  ::Math.sqrt(sum / {buf.size, 1}.max)
end

describe "Garnet::Audio advanced DSP, MixerConfig, occlusion, Doppler, and Output controls" do
  it "convolves stereo audio through partitioned FFT ConvolutionReverb" do
    # Delayed impulse at sample 10
    ir = Array(Float32).new(64, 0_f32)
    ir[10] = 1_f32
    reverb = Garnet::Audio::ConvolutionReverb.new(ir, mix: 1_f32, normalized: false)
    reverb.partition_count.should eq(1)

    # Feed two blocks (256 frames) with a unit impulse at frame 0;
    # block-based overlap-add has 1 block (128 frames) latency + 10 sample IR delay.
    buf = Slice(Float32).new(512, 0_f32)
    buf[0] = 1_f32
    buf[1] = 1_f32
    reverb.process(buf, 48_000)

    peak_idx = 0
    peak_val = 0_f32
    256.times do |frame|
      val = buf[frame * 2].abs
      if val > peak_val
        peak_val = val
        peak_idx = frame
      end
    end
    peak_idx.should eq(138)
    peak_val.should be_close(1_f32, 1e-3_f32)

    hall = Garnet::Audio::ConvolutionReverb.synthetic(0.15, sample_rate: 48_000, mix: 0.5_f32)
    hall.partition_count.should be > 1
    tone = sine_buffer(256, 440.0)
    hall.process(tone, 48_000)
    rms_of(tone).should be > 0.1
    hall.reset
  end

  it "applies spherical-head ITD/ILD cues in HrtfPanner" do
    panner = Garnet::Audio::HrtfPanner.new
    panner.set_direction(1.0, 0.0, 0.0) # directly to the right
    panner.azimuth.should be_close(::Math::PI.to_f32 * 0.5_f32, 1e-4_f32)

    buf = sine_buffer(512, 1500.0)
    panner.process(buf, 48_000)
    sum_l = 0.0
    sum_r = 0.0
    512.times do |frame|
      sum_l += buf[frame * 2].abs
      sum_r += buf[frame * 2 + 1].abs
    end
    sum_r.should be > sum_l * 1.5
  end

  it "detects dominant sine frequency in SpectrumAnalyzer" do
    analyzer = Garnet::Audio::SpectrumAnalyzer.new(1024, smoothing: 0_f32)
    rate = 48_000
    freq = 1500.0
    buf = sine_buffer(1024, freq, rate, 0.9_f32)
    analyzer.process(buf, rate)

    analyzer.peak.should be_close(0.9_f32, 0.05_f32)
    analyzer.rms.should be > 0.5_f32
    bins = analyzer.frequency_data
    bins.size.should eq(512)
    expected_bin = (freq * 1024.0 / rate.to_f64).round.to_i
    max_bin = bins.each_with_index.max_by(&.[0])[1]
    (max_bin - expected_bin).abs.should be <= 1
    analyzer.byte_frequency_data.size.should eq(512)
  end

  it "attenuates hot signals in LookaheadCompressor and saturates cleanly in WaveShaperEffect" do
    comp = Garnet::Audio::LookaheadCompressor.limiter(ceiling_db: -6_f32, lookahead_ms: 6_f32)
    loud = sine_buffer(2048, 440.0, 48_000, 1.0_f32)
    comp.process(loud, 48_000)
    comp.gain_reduction_db.should be < -2_f32

    shaper = Garnet::Audio::WaveShaperEffect.tanh(6.0, oversample: Garnet::Audio::WaveShaperEffect::Oversample::X4)
    signal = sine_buffer(256, 440.0, 48_000, 0.8_f32)
    shaper.process(signal, 48_000)
    signal.all?(&.finite?).should be_true
    rms_of(signal).should be > 0.5
  end

  it "serializes all DSP effects and aux SendConfig routes in MixerConfig" do
    config = Garnet::Audio::MixerConfig.new(
      master_gain: 0.9_f32,
      master_effects: [
        Garnet::Audio::EffectConfig.new("lookahead_limiter", {"ceiling_db" => JSON::Any.new(-1.0)}),
        Garnet::Audio::EffectConfig.new("spectrum_analyzer", {"fft_size" => JSON::Any.new(512_i64)}),
      ],
      buses: [
        Garnet::Audio::BusConfig.new(
          "sfx",
          effects: [
            Garnet::Audio::EffectConfig.new("distortion", {"kind" => JSON::Any.new("soft_clip"), "drive" => JSON::Any.new(3.0)}),
            Garnet::Audio::EffectConfig.new("eq", {"low_gain_db" => JSON::Any.new(2.0)}),
            Garnet::Audio::EffectConfig.new("waveshaper", {"drive" => JSON::Any.new(4.0), "oversample" => JSON::Any.new("x2")}),
            Garnet::Audio::EffectConfig.new("hrtf_panner", {"azimuth" => JSON::Any.new(0.4)}),
          ],
          sends: [Garnet::Audio::SendConfig.new("hall", 0.35_f32, pre_fader: true)]
        ),
        Garnet::Audio::BusConfig.new(
          "hall",
          effects: [Garnet::Audio::EffectConfig.new("convolution_reverb", {"duration_seconds" => JSON::Any.new(0.1)})]
        ),
      ]
    )

    reloaded = Garnet::Audio::MixerConfig.from_json(config.to_json)
    mixer = Garnet::Audio::Mixer.new(48_000)
    buses = reloaded.apply_to(mixer)
    buses.has_key?("sfx").should be_true
    buses.has_key?("hall").should be_true
    sends = mixer.sends(buses["sfx"])
    sends.size.should eq(1)
    sends.first.to_bus.should eq(buses["hall"])
    sends.first.pre_fader.should be_true
    mixer.close
  end

  it "applies per-voice occlusion LPF and Doppler pitch in SpatialMixer" do
    # High-frequency tone (8 kHz) clearly differentiates occluded vs clear LPF
    raw = sine_buffer(1024, 8000.0, 48_000, 0.8_f32)
    sound = Garnet::Audio::Sound.new(raw, 48_000)

    clear_mixer = Garnet::Audio::Mixer.new(48_000)
    clear_spatial = Garnet::Audio::SpatialMixer.new(clear_mixer)
    clear_spatial.listeners = [Garnet::Audio::Listener.new(Garnet::Audio::Position.new(0, 0, 0), Garnet::Audio::Position.new(1, 0, 0))]
    clear_voice = clear_spatial.play(sound, position: Garnet::Audio::Position.new(2, 0, 0), occlusion: 0_f32)
    clear_voice.should_not be_nil
    clear_out = Slice(Float32).new(1024 * 2, 0_f32)
    clear_mixer.render(clear_out)

    occ_mixer = Garnet::Audio::Mixer.new(48_000)
    occ_spatial = Garnet::Audio::SpatialMixer.new(occ_mixer)
    occ_spatial.listeners = [Garnet::Audio::Listener.new(Garnet::Audio::Position.new(0, 0, 0), Garnet::Audio::Position.new(1, 0, 0))]
    occ_voice = occ_spatial.play(
      sound,
      position: Garnet::Audio::Position.new(2, 0, 0),
      velocity: Garnet::Audio::Position.new(-50.0, 0.0, 0.0),
      doppler: 1.0,
      occlusion: 0.95_f32
    )
    occ_voice.should_not be_nil
    occ_out = Slice(Float32).new(1024 * 2, 0_f32)
    occ_mixer.render(occ_out)

    rms_of(occ_out).should be < rms_of(clear_out) * 0.25
    clear_mixer.close
    occ_mixer.close
  end

  it "exposes Output commands for occlusion, snapshots, clocks, modulators, and channel meters" do
    output = Garnet::Audio::Output.new(48_000)
    headless = Garnet::Audio::Headless.new(output)
    sound = Garnet::Audio::Sound.new(sine_buffer(2048, 440.0, 48_000, 0.8_f32), 48_000)

    clock_handle = nil.as(Garnet::Audio::ClockHandle?)
    mod_handle = nil.as(Garnet::Audio::ModulatorHandle?)
    output.send do |engine|
      clock_handle = engine.mixer.add_clock(Garnet::Audio::ClockSpeed.beats_per_minute(120.0))
      mod_handle = engine.mixer.add_tweener(0.0)
      nil
    end
    headless.render(64)

    clock = clock_handle.as(Garnet::Audio::ClockHandle)
    mod = mod_handle.as(Garnet::Audio::ModulatorHandle)
    output.start_clock(clock)
    output.set_clock_speed(clock, Garnet::Audio::ClockSpeed.beats_per_minute(140.0))
    output.set_modulator(mod, 0.75)

    snap = Garnet::Audio::MixerSnapshot.new("duck", {"effects" => 0.5_f32})
    output.apply_snapshot(snap)
    cue = output.play(sound, Garnet::Audio::Channel::Effects)
    output.occlusion(cue, 0.25_f32)
    headless.render(512)

    output.meter(Garnet::Audio::Channel::Effects).peak_left.should be > 0_f32
    output.meter(Garnet::Audio::Channel::Master).peak_left.should be > 0_f32
    headless.engine.mixer.clock_ticking?(clock).should be_true
    headless.engine.mixer.modulator_value(mod).should be_close(0.75, 1e-4)

    output.pause_clock(clock)
    headless.render(64)
    headless.engine.mixer.clock_ticking?(clock).should be_false
    headless.close
  end
end
