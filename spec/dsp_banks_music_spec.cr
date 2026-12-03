require "spec"
require "../src/garnet-audio"

private def sine_sound(freq_hz : Float64, frames : Int32, sample_rate : Int32 = 48_000, amplitude : Float32 = 0.8_f32) : Garnet::Audio::Sound
  samples = Slice(Float32).new(frames * 2) do |idx|
    frame = idx // 2
    (::Math.sin(2.0 * ::Math::PI * freq_hz * frame / sample_rate) * amplitude).to_f32
  end
  Garnet::Audio::Sound.new(samples, sample_rate)
end

private def dc_sound(level : Float32, frames : Int32, sample_rate : Int32 = 48_000) : Garnet::Audio::Sound
  Garnet::Audio::Sound.new(Slice(Float32).new(frames * 2, level), sample_rate)
end

private def block_rms(buffer : Slice(Float32)) : Float64
  return 0.0 if buffer.empty?
  sum = 0.0
  buffer.each { |sample| sum += sample.to_f64 * sample.to_f64 }
  ::Math.sqrt(sum / buffer.size)
end

describe "Audio DSP effects, mixer snapshots, Doppler, variation banks, and adaptive music" do
  it "attenuates high frequencies with a low-pass BiquadFilter and compresses loud peaks" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    bus = mixer.bus(mixer.master, 1.0_f32)
    mixer.add_effect(bus, Garnet::Audio::BiquadFilter.new(:low_pass, cutoff_hz: 400.0))

    low_tone = sine_sound(100.0, 4800)
    high_tone = sine_sound(6000.0, 4800)
    buf = Slice(Float32).new(4800 * 2, 0_f32)

    mixer.play(low_tone, bus: bus)
    mixer.render(buf)
    low_rms = block_rms(buf[1000..])

    mixer.play(high_tone, bus: bus)
    mixer.render(buf)
    high_rms = block_rms(buf[1000..])

    low_rms.should be > 0.45
    high_rms.should be < 0.05

    # Compressor reduces a hot 0.9 signal above -18 dB threshold.
    comp_bus = mixer.bus(mixer.master, 1.0_f32)
    comp = Garnet::Audio::Compressor.new(threshold_db: -18.0, ratio: 8.0, attack_ms: 1.0, release_ms: 50.0)
    mixer.add_effect(comp_bus, comp)
    mixer.play(sine_sound(440.0, 4800, amplitude: 0.9_f32), bus: comp_bus)
    mixer.render(buf)
    comp.last_gain_reduction_db.should be > 6.0
    block_rms(buf[2000..]).should be < 0.35
  end

  it "produces decaying echo and reverb tails after an impulse ends" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    delay_bus = mixer.bus(mixer.master, 1.0_f32)
    mixer.add_effect(delay_bus, Garnet::Audio::DelayEffect.new(delay_seconds: 0.05, feedback: 0.5_f32, mix: 0.5_f32))

    impulse = dc_sound(0.8_f32, 240)
    mixer.play(impulse, bus: delay_bus)

    first = Slice(Float32).new(2400 * 2, 0_f32)
    second = Slice(Float32).new(2400 * 2, 0_f32)
    mixer.render(first)
    mixer.render(second)
    block_rms(second).should be > 0.05

    rev_mixer = Garnet::Audio::Mixer.new(48_000)
    rev_bus = rev_mixer.bus(rev_mixer.master, 1.0_f32)
    rev_mixer.add_effect(rev_bus, Garnet::Audio::ReverbEffect.new(room_size: 0.8_f32, damping: 0.2_f32, mix: 0.5_f32))
    rev_mixer.play(impulse, bus: rev_bus)
    rev_mixer.render(first)
    rev_mixer.render(second)
    block_rms(second).should be > 0.005
  end

  it "loads .mixer.json configs, ramps snapshots smoothly, and measures bus meters" do
    config = Garnet::Audio::MixerConfig.from_json(<<-JSON)
      {
        "version": 1,
        "master_gain": 1.0,
        "master_effects": [{"type": "limiter", "params": {"ceiling_db": -0.5}}],
        "buses": [
          {"name": "music", "parent": "master", "gain": 1.0, "effects": []},
          {"name": "sfx", "parent": "master", "gain": 0.8, "effects": [{"type": "biquad", "params": {"mode": "low_pass", "cutoff_hz": 8000.0}}]}
        ],
        "snapshots": {
          "paused": {"name": "paused", "bus_gains": {"music": 0.2, "sfx": 0.0}}
        }
      }
      JSON

    mixer = Garnet::Audio::Mixer.new(48_000)
    buses = config.apply_to(mixer)
    mixer.play(dc_sound(0.5_f32, 9600), bus: buses["music"])

    buf = Slice(Float32).new(2400 * 2, 0_f32)
    mixer.render(buf)
    mixer.meter(buses["music"]).rms_left.should be_close(0.5_f32, 0.02_f32)

    # Ramp music bus from 1.0 -> 0.2 over 50ms (2400 frames).
    mixer.apply_snapshot(config.snapshots["paused"], buses, 50.milliseconds)
    mixer.render(buf)
    # Mid-ramp output is strictly between final and initial levels.
    mixer.meter(buses["music"]).rms_left.should be < 0.45_f32
    mixer.meter(buses["music"]).rms_left.should be > 0.15_f32

    mixer.render(buf)
    mixer.meter(buses["music"]).rms_left.should be_close(0.1_f32, 0.02_f32)
  end

  it "computes Doppler pitch shift and occlusion attenuation/cutoff" do
    approach = Garnet::Audio.doppler_pitch(
      Garnet::Audio::Position.new(0, 0, 0), Garnet::Audio::Position.new(0, 0, 0),
      Garnet::Audio::Position.new(10, 0, 0), Garnet::Audio::Position.new(-34.3, 0, 0),
    )
    recede = Garnet::Audio.doppler_pitch(
      Garnet::Audio::Position.new(0, 0, 0), Garnet::Audio::Position.new(0, 0, 0),
      Garnet::Audio::Position.new(10, 0, 0), Garnet::Audio::Position.new(34.3, 0, 0),
    )
    approach.should be > 1.08_f32
    recede.should be < 0.92_f32

    open_gain, open_cut = Garnet::Audio.occlusion_params(0.0)
    blocked_gain, blocked_cut = Garnet::Audio.occlusion_params(1.0)
    open_gain.should eq(1.0_f32)
    open_cut.should be_close(20_000.0, 1.0)
    blocked_gain.should be_close(0.15_f32, 0.01_f32)
    blocked_cut.should be_close(450.0, 1.0)
  end

  it "plays garnet-sfx-bank-v1 variations with weighted no-repeat shuffle, jitter, cooldowns, sequence and switch" do
    bank = Garnet::Audio::SfxBank.from_json(<<-JSON)
      {
        "version": 1,
        "format": "garnet-sfx-bank-v1",
        "groups": {
          "footstep": {
            "mode": "weighted_no_repeat",
            "bus": "sfx",
            "gain": 0.8,
            "gain_jitter": 0.1,
            "pitch": 1.0,
            "pitch_jitter": 0.08,
            "cooldown_seconds": 0.05,
            "max_voices": 4,
            "entries": [
              {"sound": "step_a", "weight": 1.0},
              {"sound": "step_b", "weight": 2.0},
              {"sound": "step_c", "weight": 1.0}
            ]
          },
          "combo": {
            "mode": "sequence",
            "entries": [
              {"sound": "step_a"},
              {"sound": "step_b"},
              {"sound": "step_c"}
            ]
          },
          "impact": {
            "mode": "switch",
            "switch_parameter": "surface",
            "switch_cases": {"wood": 0, "stone": 1},
            "entries": [
              {"sound": "step_a"},
              {"sound": "step_b"}
            ]
          }
        }
      }
      JSON

    mixer = Garnet::Audio::Mixer.new(48_000)
    sfx_bus = mixer.bus(mixer.master, 1.0_f32)
    sounds = {
      "step_a" => dc_sound(0.2_f32, 480),
      "step_b" => dc_sound(0.3_f32, 480),
      "step_c" => dc_sound(0.4_f32, 480),
    }
    player = Garnet::Audio::SfxBankPlayer.new(bank, sounds, mixer, {"sfx" => sfx_bus}, seed: 42_i64)
    step_buf = Slice(Float32).new(2400 * 2, 0_f32) # 50ms = exact cooldown

    # Cooldown suppresses immediate retrigger.
    first = player.trigger("footstep").should_not be_nil
    player.trigger("footstep").should be_nil

    # Across 20 cooled-down plays, no two consecutive entries repeat and pitch/gain stay in jitter range.
    last_idx = first.entry_index
    20.times do
      mixer.render(step_buf)
      played = player.trigger("footstep").should_not be_nil
      played.entry_index.should_not eq(last_idx)
      played.gain.should be >= 0.69_f32
      played.gain.should be <= 0.91_f32
      played.pitch.should be >= 0.91_f32
      played.pitch.should be <= 1.09_f32
      last_idx = played.entry_index
    end

    # Sequence plays 0, 1, 2, 0 deterministically.
    seq = Array.new(4) { player.trigger("combo").should_not(be_nil).sound_id }
    seq.should eq(["step_a", "step_b", "step_c", "step_a"])

    # Parameter switch selects matching variation.
    player.trigger("impact", parameters: {"surface" => "stone"}).should_not(be_nil).sound_id.should eq("step_b")
    player.trigger("impact", parameters: {"surface" => "wood"}).should_not(be_nil).sound_id.should eq("step_a")
  end

  it "runs garnet-adaptive-music-v1 stems phase-locked with sample-exact bar-quantized equal-power crossfades" do
    # 120 BPM, 4/4 => 0.5s/beat (24,000 frames), 2.0s/bar (96,000 frames) at 48 kHz.
    music = Garnet::Audio::AdaptiveMusic.from_json(<<-JSON)
      {
        "version": 1,
        "format": "garnet-adaptive-music-v1",
        "bpm": 120.0,
        "beats_per_bar": 4,
        "bus": "music",
        "initial_state": "explore",
        "stems": [
          {"name": "pad", "sound": "pad_loop", "gain": 1.0},
          {"name": "drums", "sound": "drums_loop", "gain": 1.0}
        ],
        "states": {
          "explore": {"stem_gains": {"pad": 1.0, "drums": 0.0}},
          "combat":  {"stem_gains": {"pad": 0.0, "drums": 1.0}}
        }
      }
      JSON

    mixer = Garnet::Audio::Mixer.new(48_000)
    music_bus = mixer.bus(mixer.master, 1.0_f32)
    # Orthogonal sine frequencies: 200 Hz pad, 500 Hz drums, both 1 bar long.
    sounds = {
      "pad_loop"   => sine_sound(200.0, 96_000, amplitude: 0.5_f32),
      "drums_loop" => sine_sound(500.0, 96_000, amplitude: 0.5_f32),
    }

    player = Garnet::Audio::AdaptiveMusicPlayer.new(music, sounds, mixer, music_bus)
    player.start

    # Render half a bar (48,000 frames) in "explore".
    half_bar = Slice(Float32).new(48_000 * 2, 0_f32)
    mixer.render(half_bar)
    explore_rms = block_rms(half_bar)

    # Request transition to "combat" quantized to the next bar boundary (frame 96,000) with a 2-beat (48,000-frame) crossfade.
    start_frame, dur_frames = player.transition_to("combat", quantize_bars: 1, crossfade_beats: 2.0)
    start_frame.should eq(96_000_u64)
    dur_frames.should eq(48_000_u64)

    # Advance remaining half of bar 1 (still explore, before bar 2 starts).
    mixer.render(half_bar)
    block_rms(half_bar).should be_close(explore_rms, 0.01)

    # Render across the 2-beat equal-power crossfade: orthogonal signals satisfy
    # sqrt(cos^2(t) + sin^2(t)) == 1, so RMS stays constant across the fade!
    fade_buf = Slice(Float32).new(48_000 * 2, 0_f32)
    mixer.render(fade_buf)
    block_rms(fade_buf).should be_close(explore_rms, 0.02)

    # After the crossfade completes, combat state is at full strength.
    mixer.render(half_bar)
    block_rms(half_bar).should be_close(explore_rms, 0.01)
  end
end
