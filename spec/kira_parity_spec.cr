require "spec"
require "../src/garnet-audio"

private class ToneSource < Garnet::Audio::SoundSource
  getter total_frames : Int64
  getter rendered_frames : Int64 = 0_i64
  getter? closed = false
  getter max_chunk : Int32
  @level : Float32

  def initialize(@total_frames : Int64, @level : Float32 = 0.5_f32, @max_chunk : Int32 = 1024)
  end

  def render(output : Slice(Float32), sample_rate : Int32) : Int32
    remaining = @total_frames - @rendered_frames
    return 0 if remaining <= 0
    max_frames = {output.size // 2, @max_chunk}.min
    count = {remaining.to_i, max_frames}.min
    count.times do |frame|
      idx = frame * 2
      output[idx] = @level
      output[idx + 1] = -@level
    end
    @rendered_frames += count
    count
  end

  def finished? : Bool
    @rendered_frames >= @total_frames
  end

  def seek(frame : Int64) : Bool
    return false if frame < 0 || frame > @total_frames
    @rendered_frames = frame
    true
  end

  def close : Nil
    @closed = true
  end
end

private class RampSource < Garnet::Audio::SoundSource
  getter total_frames : Int64
  @cursor = 0_i64

  def initialize(@total_frames : Int64)
  end

  def render(output : Slice(Float32), sample_rate : Int32) : Int32
    remaining = @total_frames - @cursor
    return 0 if remaining <= 0
    count = {output.size // 2, remaining.to_i}.min
    count.times do |frame|
      val = ((@cursor + frame).to_f64 / @total_frames.to_f64).to_f32
      idx = frame * 2
      output[idx] = val
      output[idx + 1] = val
    end
    @cursor += count
    count
  end

  def finished? : Bool
    @cursor >= @total_frames
  end
end

private def kira_dc(level : Float32, frames : Int32, sample_rate : Int32 = 48_000) : Garnet::Audio::Sound
  Garnet::Audio::Sound.new(Slice(Float32).new(frames * 2, level), sample_rate)
end

private def kira_sine(freq_hz : Float64, frames : Int32, sample_rate : Int32 = 48_000,
                      amplitude : Float32 = 0.5_f32) : Garnet::Audio::Sound
  samples = Slice(Float32).new(frames * 2) do |idx|
    frame = idx // 2
    (::Math.sin(2.0 * ::Math::PI * freq_hz * frame / sample_rate) * amplitude).to_f32
  end
  Garnet::Audio::Sound.new(samples, sample_rate)
end

private def kira_rms(buffer : Slice(Float32)) : Float64
  return 0.0 if buffer.empty?
  sum = 0.0
  buffer.each { |sample| sum += sample.to_f64 * sample.to_f64 }
  ::Math.sqrt(sum / buffer.size)
end

describe "Kira parity: Easing and Tween" do
  it "evaluates all Easing curves accurately at t=0, 0.25, 0.5, 0.75, 1.0" do
    curves = [
      {Garnet::Audio::Easing.linear, 0.25, 0.5, 0.75},
      {Garnet::Audio::Easing.in_powf(2.0), 0.0625, 0.25, 0.5625},
      {Garnet::Audio::Easing.out_powf(2.0), 0.4375, 0.75, 0.9375},
      {Garnet::Audio::Easing.in_out_powf(2.0), 0.125, 0.5, 0.875},
      {Garnet::Audio::Easing.in_powi(3), 0.015625, 0.125, 0.421875},
      {Garnet::Audio::Easing.out_powi(3), 0.578125, 0.875, 0.984375},
      {Garnet::Audio::Easing.in_out_powi(3), 0.0625, 0.5, 0.9375},
      {Garnet::Audio::Easing.smooth_step, 0.15625, 0.5, 0.84375},
    ]

    curves.each do |easing, at_quarter, at_half, at_three_quarters|
      easing.apply(-0.5).should be_close(0.0, 1e-9)
      easing.apply(0.0).should be_close(0.0, 1e-9)
      easing.apply(0.25).should be_close(at_quarter, 1e-9)
      easing.apply(0.5).should be_close(at_half, 1e-9)
      easing.apply(0.75).should be_close(at_three_quarters, 1e-9)
      easing.apply(1.0).should be_close(1.0, 1e-9)
      easing.apply(1.5).should be_close(1.0, 1e-9)
    end
  end

  it "tweens voice gain, pan, pitch, and bus gain with easing curves" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    bus = mixer.bus(mixer.master, 1.0_f32)
    sound = kira_dc(1.0_f32, 48_000)
    voice = mixer.play(sound, bus: bus, gain: 0.0_f32, pan: -1.0_f32)

    # Ease-in quadratic gain ramp 0.0 -> 1.0 over 1000 frames (at 48 kHz = 1000/48000 s).
    duration = 1000.0 / 48_000.0
    mixer.set_gain(voice, 1.0_f32, tween: Garnet::Audio::Tween.new(duration: duration, easing: Garnet::Audio::Easing.in_powf(2.0)))
    mixer.set_pan(voice, 1.0_f32, tween: Garnet::Audio::Tween.new(duration: duration, easing: Garnet::Audio::Easing.linear))

    buf = Slice(Float32).new(1000 * 2, 0_f32)
    mixer.render(buf)

    # At frame 0: gain == 0.0
    buf[0].should be_close(0.0_f32, 1e-5_f32)
    # At frame 500 (t = 0.5): gain == 0.25, pan == 0.0 -> both channels 0.25
    buf[500 * 2].should be_close(0.25_f32, 1e-3_f32)
    buf[500 * 2 + 1].should be_close(0.25_f32, 1e-3_f32)
    # At frame 999 (t ~ 1.0): gain ~ 1.0, pan ~ 1.0 -> left ~ 0.0, right ~ 1.0
    buf[999 * 2].should be_close(0.0_f32, 5e-3_f32)
    buf[999 * 2 + 1].should be_close(1.0_f32, 5e-3_f32)

    # Bus gain tween with delay
    mixer.set_bus_gain(bus, 0.2_f32, tween: Garnet::Audio::Tween.new(
      start_time: Garnet::Audio::StartTime.delay(500.0 / 48_000.0),
      duration: 500.0 / 48_000.0,
    ))
    mixer.render(buf)
    # Before delay (frame 250): bus gain still 1.0 (voice right channel == 1.0)
    buf[250 * 2 + 1].should be_close(1.0_f32, 1e-3_f32)
    # Mid-tween (frame 750): bus gain == 0.6
    buf[750 * 2 + 1].should be_close(0.6_f32, 1e-2_f32)
    mixer.gain(bus).should be_close(0.2_f32, 1e-4_f32)
  end
end

describe "Kira parity: Clocks and clock-scheduled playback" do
  it "ticks at BPM and ticks/sec, supports pause/start/stop and speed tweens" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    bpm_clock = mixer.add_clock(Garnet::Audio::ClockSpeed.beats_per_minute(120.0))
    tps_clock = mixer.add_clock(Garnet::Audio::ClockSpeed.ticks_per_second(4.0))

    half_sec = Slice(Float32).new(24_000 * 2, 0_f32)
    mixer.render(half_sec)
    mixer.clock_time(bpm_clock).ticks.should be_close(1.0, 1e-9)
    mixer.clock_time(tps_clock).ticks.should be_close(2.0, 1e-9)

    mixer.clock_pause(bpm_clock)
    mixer.clock_ticking?(bpm_clock).should be_false
    mixer.render(half_sec)
    mixer.clock_time(bpm_clock).ticks.should be_close(1.0, 1e-9)
    mixer.clock_time(tps_clock).ticks.should be_close(4.0, 1e-9)

    mixer.clock_start(bpm_clock)
    mixer.clock_set_speed(bpm_clock, Garnet::Audio::ClockSpeed.beats_per_minute(240.0))
    mixer.render(half_sec)
    mixer.clock_time(bpm_clock).ticks.should be_close(3.0, 1e-9)

    mixer.clock_stop(bpm_clock)
    mixer.clock_ticking?(bpm_clock).should be_false
    mixer.clock_time(bpm_clock).ticks.should eq(0.0)
  end

  it "triggers voices and parameter tweens at the exact sample frame of ClockTime" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    # 120 BPM = 2 beats/sec => beat 1.0 lands at EXACTLY sample frame 24,000.
    clock = mixer.add_clock(Garnet::Audio::ClockSpeed.beats_per_minute(120.0))
    click = kira_dc(0.8_f32, 100)

    voice = mixer.play(click, start_time: Garnet::Audio::StartTime.clock(clock, 1.0))
    # Also schedule a gain drop to 0.25 at beat 1.0 + 10 frames (tick = 1.0 + 10 * 2 / 48000).
    drop_tick = 1.0 + 10.0 * 2.0 / 48_000.0
    mixer.set_gain(voice, 0.25_f32, tween: Garnet::Audio::Tween.new(
      start_time: Garnet::Audio::StartTime.clock(clock, drop_tick),
      duration: 0.0,
    ))

    buf = Slice(Float32).new(30_000 * 2, 0_f32)
    mixer.render(buf)

    # Every frame strictly before 24,000 is silent.
    buf[23_999 * 2].should eq(0.0_f32)
    # Exact frame 24,000 starts at full 0.8 level.
    buf[24_000 * 2].should be_close(0.8_f32, 1e-6_f32)
    buf[24_009 * 2].should be_close(0.8_f32, 1e-6_f32)
    # Exact frame 24,010 drops to 0.8 * 0.25 = 0.2.
    buf[24_010 * 2].should be_close(0.2_f32, 1e-5_f32)
    # Finishes at exact frame 24,100.
    buf[24_100 * 2].should eq(0.0_f32)
    events = mixer.drain_events
    events.size.should eq(1)
    events[0].sample_frame.should eq(24_100_u64)
  end
end

describe "Kira parity: Modulators (LFO and Tweener)" do
  it "drives voice gain, pan, pitch, and bus gain from LFO and Tweener modulators" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    # 1 Hz sine LFO: at t=0 -> 0, t=0.25s (frame 12,000) -> +1, t=0.75s (frame 36,000) -> -1
    lfo = mixer.add_lfo(waveform: Garnet::Audio::LfoWaveform::Sine, frequency: 1.0, amplitude: 1.0, offset: 0.0, phase: 0.0)
    voice_sound = kira_dc(1.0_f32, 48_000)
    voice = mixer.play(voice_sound)
    mixer.bind_voice_gain(voice, lfo, Garnet::Audio::ModulatorMapping.new(-1.0, 1.0, 0.2, 0.8))

    buf = Slice(Float32).new(48_000 * 2, 0_f32)
    mixer.render(buf)

    buf[0].should be_close(0.5_f32, 1e-3_f32)
    buf[12_000 * 2].should be_close(0.8_f32, 1e-3_f32)
    buf[24_000 * 2].should be_close(0.5_f32, 1e-3_f32)
    buf[36_000 * 2].should be_close(0.2_f32, 1e-3_f32)

    # Tweener driving bus gain + voice pan
    tweener = mixer.add_tweener(0.0)
    bus = mixer.bus(mixer.master, 1.0_f32)
    mixer.bind_bus_gain(bus, tweener, Garnet::Audio::ModulatorMapping.new(0.0, 1.0, 0.1, 0.9))

    pan_lfo = mixer.add_lfo(Garnet::Audio::LfoBuilder.new(
      waveform: Garnet::Audio::LfoWaveform::Square, frequency: 2.0, amplitude: 1.0, offset: 0.0, starting_phase: 0.0
    ))
    v2 = mixer.play(kira_dc(1.0_f32, 24_000), bus: bus)
    mixer.bind_voice_pan(v2, pan_lfo, Garnet::Audio::ModulatorMapping.new(-1.0, 1.0, -1.0, 1.0))

    mixer.set_modulator_value(tweener, 1.0, tween: Garnet::Audio::Tween.new(duration: 0.5))
    half_buf = Slice(Float32).new(24_000 * 2, 0_f32)
    mixer.render(half_buf)

    mixer.modulator_value(tweener).should be_close(1.0, 1e-5)
    # First quarter (square == +1 -> pan +1 -> right only); at frame 0 bus gain == 0.1
    half_buf[0].should be_close(0.0_f32, 1e-4_f32)
    half_buf[1].should be_close(0.1_f32, 1e-3_f32)
    # Second quarter (frame 12,000, square == -1 -> pan -1 -> left only); at t=0.5 bus gain == 0.5
    half_buf[12_000 * 2].should be_close(0.5_f32, 1e-2_f32)
    half_buf[12_000 * 2 + 1].should be_close(0.0_f32, 1e-4_f32)

    # Pitch modulation on an in-memory ramp sound
    ramp_samples = Slice(Float32).new(1000 * 2) { |idx| ((idx // 2).to_f64 / 1000.0).to_f32 }
    ramp_sound = Garnet::Audio::Sound.new(ramp_samples, 48_000)
    pitch_tw = mixer.add_tweener(2.0)
    v3 = mixer.play(ramp_sound)
    mixer.bind_voice_pitch(v3, pitch_tw, Garnet::Audio::ModulatorMapping.new(0.5, 2.0, 0.5, 2.0))
    pitch_buf = Slice(Float32).new(600 * 2, 0_f32)
    mixer.render(pitch_buf)
    # At pitch 2.0, 1000-frame sound completes at frame 500!
    pitch_events = mixer.drain_events
    pitch_events.any? { |evt| evt.voice == v3 && evt.kind.finished? && evt.sample_frame == mixer.sample_clock - 100_u64 }.should be_true
  end

  it "supports all LfoWaveform shapes including Triangle, Saw, Noise and clock-synced phase" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    clock = mixer.add_clock(Garnet::Audio::ClockSpeed.ticks_per_second(2.0))
    tri = mixer.add_lfo(waveform: Garnet::Audio::LfoWaveform::Triangle, clock: clock, cycles_per_tick: 0.5)
    saw = mixer.add_lfo(waveform: Garnet::Audio::LfoWaveform::Saw, frequency: 1.0)
    noise = mixer.add_lfo(waveform: Garnet::Audio::LfoWaveform::Noise, amplitude: 0.5, offset: 0.5)

    quarter = Slice(Float32).new(12_000 * 2, 0_f32)
    mixer.render(quarter)
    # After 0.25s: clock ticks = 0.5, tri phase = 0.25 -> peak +1.0; saw phase = 0.25 -> -0.5
    mixer.modulator_value(tri).should be_close(1.0, 1e-5)
    mixer.modulator_value(saw).should be_close(-0.5, 1e-5)
    noise_val = mixer.modulator_value(noise)
    noise_val.should be >= 0.0
    noise_val.should be <= 1.0
  end
end

describe "Kira parity: Aux Send Routing (SendTrack)" do
  it "routes pre-fader and post-fader sends in topological order and rejects cycles" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    # Create send bus BEFORE source bus to prove topological sorting works regardless of index order!
    fx_bus = mixer.bus(mixer.master, 1.0_f32)
    mixer.add_effect(fx_bus, Garnet::Audio::DelayEffect.new(delay_seconds: 0.01, feedback: 0.0_f32, mix: 1.0_f32))
    dry_bus = mixer.bus(mixer.master, 0.2_f32)

    # Post-fader send at gain 0.5: dry_bus (0.2) * send (0.5) = 0.1 into fx_bus
    mixer.add_send(dry_bus, fx_bus, 0.5_f32, pre_fader: false)
    mixer.sends(dry_bus).size.should eq(1)

    mixer.play(kira_dc(1.0_f32, 480), bus: dry_bus)
    block1 = Slice(Float32).new(480 * 2, 0_f32) # 10ms = delay length
    block2 = Slice(Float32).new(480 * 2, 0_f32)
    mixer.render(block1)
    mixer.render(block2)

    # Block 1 has dry signal (0.2); block 2 has delayed wet signal from post-fader send (0.1).
    block1[0].should be_close(0.2_f32, 1e-4_f32)
    block2[0].should be_close(0.1_f32, 1e-4_f32)

    # Pre-fader send ignores dry_bus fader (0.2) -> sends full 1.0 * 0.5 = 0.5!
    mixer.add_send(dry_bus, fx_bus, 0.5_f32, pre_fader: true)
    mixer.play(kira_dc(1.0_f32, 480), bus: dry_bus)
    mixer.render(block1)
    mixer.render(block2)
    block1[0].should be_close(0.2_f32, 1e-4_f32)
    block2[0].should be_close(0.5_f32, 1e-4_f32)

    # Tweening send gain and removing send
    mixer.set_send_gain(dry_bus, fx_bus, 0.25_f32, tween: Garnet::Audio::Tween.instant)
    mixer.sends(dry_bus).first.gain.should be_close(0.25_f32, 1e-5_f32)
    mixer.remove_send(dry_bus, fx_bus)
    mixer.sends(dry_bus).should be_empty

    # Cycle rejection: self-loop, direct cycle, transitive cycle, parent->child, master->child
    bus_a = mixer.bus(mixer.master)
    bus_b = mixer.bus(mixer.master)
    bus_c = mixer.bus(mixer.master)
    child = mixer.bus(bus_a)

    expect_raises(ArgumentError) { mixer.add_send(bus_a, bus_a) }
    expect_raises(ArgumentError) { mixer.add_send(mixer.master, bus_a) }
    expect_raises(ArgumentError) { mixer.add_send(bus_a, child) }

    mixer.add_send(bus_a, bus_b, 0.5_f32)
    expect_raises(ArgumentError) { mixer.add_send(bus_b, bus_a, 0.5_f32) }
    mixer.add_send(bus_b, bus_c, 0.5_f32)
    expect_raises(ArgumentError) { mixer.add_send(bus_c, bus_a, 0.5_f32) }
  end
end

describe "Kira parity: DSP effects (Distortion, EQFilter, PanningControl, VolumeControl)" do
  it "shapes audio with DistortionEffect in all 4 modes" do
    hard = Garnet::Audio::DistortionEffect.new(Garnet::Audio::DistortionKind::HardClip, drive: 4.0_f32, mix: 1.0_f32)
    buf = Slice[0.5_f32, -0.5_f32, 0.1_f32, -0.1_f32]
    hard.process(buf, 48_000)
    buf[0].should be_close(1.0_f32, 1e-6_f32)
    buf[1].should be_close(-1.0_f32, 1e-6_f32)
    buf[2].should be_close(0.4_f32, 1e-6_f32)

    soft = Garnet::Audio::DistortionEffect.new(Garnet::Audio::DistortionKind::SoftClip, drive: 2.0_f32, mix: 1.0_f32)
    buf_soft = Slice[0.5_f32, -0.5_f32]
    soft.process(buf_soft, 48_000)
    buf_soft[0].should be_close(::Math.tanh(1.0).to_f32, 1e-5_f32)
    buf_soft[1].should be_close(::Math.tanh(-1.0).to_f32, 1e-5_f32)

    fold = Garnet::Audio::DistortionEffect.new(Garnet::Audio::DistortionKind::Foldback, drive: 3.0_f32, mix: 1.0_f32)
    buf_fold = Slice[0.4_f32, -0.4_f32] # 0.4 * 3 = 1.2 -> folds to 0.8
    fold.process(buf_fold, 48_000)
    buf_fold[0].should be_close(0.8_f32, 1e-5_f32)
    buf_fold[1].should be_close(-0.8_f32, 1e-5_f32)

    crush = Garnet::Audio::DistortionEffect.new(Garnet::Audio::DistortionKind::BitCrush, drive: 1.0_f32, mix: 1.0_f32, bit_depth: 3)
    buf_crush = Slice[0.33_f32, -0.61_f32] # steps = 4 => multiples of 0.25 -> 0.25, -0.5
    crush.process(buf_crush, 48_000)
    buf_crush[0].should be_close(0.25_f32, 1e-5_f32)
    buf_crush[1].should be_close(-0.5_f32, 1e-5_f32)
  end

  it "boosts and cuts frequency bands with 3-band EQFilter" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    bus = mixer.bus(mixer.master)
    eq = Garnet::Audio::EQFilter.new(low_gain_db: 12.0, mid_gain_db: 0.0, high_gain_db: -12.0,
      low_freq_hz: 200.0, mid_freq_hz: 1000.0, high_freq_hz: 4000.0)
    mixer.add_effect(bus, eq)

    buf = Slice(Float32).new(4800 * 2, 0_f32)
    mixer.play(kira_sine(80.0, 4800, amplitude: 0.2_f32), bus: bus)
    mixer.render(buf)
    low_rms = kira_rms(buf[1000..])

    eq.reset
    mixer.play(kira_sine(8000.0, 4800, amplitude: 0.2_f32), bus: bus)
    mixer.render(buf)
    high_rms = kira_rms(buf[1000..])

    # Unfiltered 0.2 amplitude sine RMS is ~0.1414; +12 dB boosts low, -12 dB cuts high.
    low_rms.should be > 0.35
    high_rms.should be < 0.06
  end

  it "applies equal-power PanningControl and dB/linear VolumeControl with smooth ramps" do
    panner = Garnet::Audio::PanningControl.new(0.0_f32, smoothing_seconds: 0.0)
    buf = Slice[1.0_f32, 1.0_f32]
    panner.process(buf, 48_000)
    expected_center = (::Math.sqrt(0.5)).to_f32
    buf[0].should be_close(expected_center, 1e-5_f32)
    buf[1].should be_close(expected_center, 1e-5_f32)

    panner.set_pan(-1.0_f32, 0.0)
    buf = Slice[1.0_f32, 1.0_f32]
    panner.process(buf, 48_000)
    buf[0].should be_close(1.0_f32, 1e-5_f32)
    buf[1].should be_close(0.0_f32, 1e-5_f32)

    panner.set_pan(1.0_f32, 480.0 / 48_000.0)
    ramp_buf = Slice(Float32).new(480 * 2, 1.0_f32)
    panner.process(ramp_buf, 48_000)
    panner.current_pan.should be_close(1.0_f32, 1e-4_f32)
    ramp_buf[479 * 2].should be_close(0.0_f32, 1e-3_f32)
    ramp_buf[479 * 2 + 1].should be_close(1.0_f32, 1e-3_f32)

    vol = Garnet::Audio::VolumeControl.from_db(-6.0206, smoothing_seconds: 0.0)
    vol.gain.should be_close(0.5_f32, 1e-3_f32)
    vbuf = Slice[1.0_f32, -1.0_f32]
    vol.process(vbuf, 48_000)
    vbuf[0].should be_close(0.5_f32, 1e-3_f32)
    vbuf[1].should be_close(-0.5_f32, 1e-3_f32)

    vol.set_gain(1.0_f32, 480.0 / 48_000.0)
    vramp = Slice(Float32).new(480 * 2, 1.0_f32)
    vol.process(vramp, 48_000)
    vramp[239 * 2].should be_close(0.75_f32, 1e-2_f32)
    vol.current_gain.should be_close(1.0_f32, 1e-4_f32)
  end
end

describe "Custom SoundSource playback protocol" do
  it "streams a custom SoundSource through Mixer#play_source and emits completion" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    bus = mixer.bus(mixer.master, 0.5_f32)
    source = ToneSource.new(total_frames: 600_i64, level: 0.8_f32, max_chunk: 256)

    voice = mixer.play_source(source, bus: bus, gain: 0.5_f32, pan: 0.0_f32)
    mixer.active?(voice).should be_true

    buf = Slice(Float32).new(1000 * 2, 0_f32)
    mixer.render(buf)

    # 0.8 * 0.5 (voice) * 0.5 (bus) = 0.2 on left, -0.2 on right for frames 0...600
    buf[0].should be_close(0.2_f32, 1e-5_f32)
    buf[1].should be_close(-0.2_f32, 1e-5_f32)
    buf[599 * 2].should be_close(0.2_f32, 1e-5_f32)
    buf[600 * 2].should eq(0.0_f32)

    source.finished?.should be_true
    source.closed?.should be_true
    mixer.active?(voice).should be_false

    events = mixer.drain_events
    events.should eq([Garnet::Audio::Completion.new(voice, Garnet::Audio::CompletionKind::Finished, 600_u64)])
  end

  it "supports SoundSource pitch resampling, seeking, clock start, and stop cleanup" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    clock = mixer.add_clock(Garnet::Audio::ClockSpeed.ticks_per_second(100.0))
    # 100 ticks/sec => tick 1.0 is at frame 480.
    source = RampSource.new(total_frames: 400_i64)
    voice = mixer.play_source(source, pitch: 2.0_f32, start_time: Garnet::Audio::StartTime.clock(clock, 1.0))

    buf = Slice(Float32).new(1000 * 2, 0_f32)
    mixer.render(buf)

    buf[479 * 2].should eq(0.0_f32)
    # At pitch 2.0, frame 481 reads source frame 2 => 2 / 400 = 0.005
    buf[481 * 2].should be_close(0.005_f32, 1e-4_f32)
    # 400 frames at 2x speed finishes at 480 + 200 = 680.
    events = mixer.drain_events
    events.size.should eq(1)
    events[0].voice.should eq(voice)
    events[0].kind.should eq(Garnet::Audio::CompletionKind::Finished)
    events[0].sample_frame.should eq(680_u64)

    # Stop closes custom source cleanly and supports seek
    s2 = ToneSource.new(total_frames: 500_i64, level: 0.4_f32)
    v2 = mixer.play_source(s2)
    mixer.seek(v2, 100)
    s2.rendered_frames.should eq(100_i64)
    mixer.stop(v2)
    s2.closed?.should be_true
  end
end
