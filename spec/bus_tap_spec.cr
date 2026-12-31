require "spec"
require "../src/garnet-audio/plugin"

module BusTapSpec
  alias A = Garnet::Audio

  describe A::BusTap do
    it "isolates an insert and ducked signal before and after the fader without altering sends or the master" do
      mixer = A::Mixer.new
      music = mixer.bus(gain: 0.5)
      key = mixer.bus
      aux = mixer.bus
      mixer.add_effect(music, A::VolumeControl.new(0.5))
      mixer.set_duck(music, key, A::DuckConfig.new("key", depth_db: 6, attack_ms: 0, release_ms: 0))
      mixer.add_send(music, aux, 0.25, pre_fader: true)
      tone = A::Sound.new(Slice(Float32).new(256, 0.5_f32))
      mixer.play(tone, music, loop_frames: {0, 128})
      mixer.play(tone, key, loop_frames: {0, 128})
      reference = Slice(Float32).new(256)
      mixer.render(reference)

      before = Slice(Float32).empty
      after = Slice(Float32).empty
      mixer.tap_bus(music, pre_fader: true) do |samples, clock|
        clock.should eq(128_u64)
        samples.read_only?.should be_true
        before = samples.dup
      end
      mixer.tap_bus(music) { |samples| after = samples.dup }
      output = Slice(Float32).new(256)
      mixer.render(output)
      output.should eq(reference)
      before.size.should eq(output.size)
      before.first.should be_close(0.25 * mixer.duck_gain(music), 1e-6)
      after.should eq(before.map { |sample| sample * 0.5_f32 })
      mixer.meter(aux).peak_left.should be_close(before.first * 0.25, 1e-6)
      mixer.meter(music).peak_left.should eq(after.first)
    ensure
      mixer.try(&.close)
    end

    it "delivers contiguous segments including silence and sample-accurate gain across pattern triggers" do
      mixer = A::Mixer.new
      bank = A::SfxBank.new({"hit" => A::SfxGroup.new("hit", [A::VariationEntry.new("tick")])})
      sounds = {"tick" => A::Sound.new(Slice(Float32).new(256, 0.5_f32))}
      A::SfxBankPlayer.new(bank, sounds, mixer).start_pattern("hit", A::BankPattern.new(count: 1, delay: 0.02))
      mixer.set_bus_gain(mixer.master, 0, A::Tween.linear(0.05))
      captured = [] of Float32
      starts = [] of UInt64
      mixer.tap_bus(mixer.master) do |samples, clock|
        starts << clock
        samples.each { |value| captured << value }
      end
      mixer.render(Slice(Float32).empty)
      block = Slice(Float32).new(4096)
      mixer.render(block)
      starts.should eq([0_u64, 960_u64])
      captured.should eq(block.to_a)
      captured[1920].should be > captured[2000]
      captured[2000].should be > 0
    ensure
      mixer.try(&.close)
    end

    it "preserves headroom at the master tap before device clipping" do
      mixer = A::Mixer.new
      tone = A::Sound.new(Slice[0.75_f32, -0.75_f32])
      2.times { mixer.play(tone) }
      captured = Slice(Float32).empty
      mixer.tap_bus(mixer.master) { |samples| captured = samples.dup }
      block = Slice(Float32).new(2)
      mixer.render(block)
      captured.should eq(Slice[1.5_f32, -1.5_f32])
      block.should eq(Slice[1_f32, -1_f32])
    ensure
      mixer.try(&.close)
    end

    it "supports independent taps, rejects foreign handles and detaches on close" do
      mixer = A::Mixer.new
      other = A::Mixer.new
      first = second = 0
      tap = mixer.tap_bus(mixer.master) { first += 1 }
      mixer.tap_bus(mixer.master) { second += 1 }
      expect_raises(A::Error) { other.tap_bus(mixer.master) { } }
      expect_raises(A::Error) { other.remove_tap(tap) }
      block = Slice(Float32).new(8)
      mixer.render(block)
      mixer.remove_tap(tap)
      mixer.remove_tap(tap)
      mixer.render(block)
      mixer.close
      mixer.render(block)
      {first, second}.should eq({1, 2})
    ensure
      mixer.try(&.close)
      other.try(&.close)
    end
  end
end
