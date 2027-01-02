require "spec"
require "../src/garnet-audio/plugin"

module BankSelectionSpec
  alias A = Garnet::Audio

  def self.group(mode, avoid = 1, size = 4)
    entries = Array.new(size) { |i| {sound: i.to_s, weight: i.zero? ? 1000 : 1} }
    A::SfxGroup.from_json_any("step", JSON.parse({entries: entries, mode: mode, avoid_last: avoid}.to_json))
  end

  def self.run_pattern(group, block_size = 97)
    mixer = A::Mixer.new
    bank = A::SfxBank.new({"step" => group})
    sounds = group.entries.to_h { |entry| {entry.sound, A::Sound.new(Slice(Float32).new(48, 0.25_f32))} }
    player = A::SfxBankPlayer.new(bank, sounds, mixer)
    picks = [] of Int32
    pattern = A::BankPattern.new(count: 40, interval: 0.05, seed: 42_i64)
    run = player.start_pattern("step", pattern, observer: ->(event : A::BankAttempt) {
      event.result.try { |hit| picks << hit.entry_index }
      nil
    })
    block = Slice(Float32).new(block_size * 2)
    while run.repeating?
      mixer.render(block)
    end
    picks
  end

  describe "bank selection" do
    it "excludes recent entries even when the first entry dominates the weights" do
      picks = run_pattern(group("weighted_no_repeat", 2))
      picks.size.should eq(40)
      picks.each_cons(3, &.uniq.size.should(eq(3)))
      picks.count(0).should be > 8
    end

    it "draws every entry once per shuffle and honors the window across cycles and skips" do
      steps = group("shuffle", 2).copy_with(cooldown_seconds: 0.075)
      picks = run_pattern(steps)
      picks.size.should eq(20)
      picks.each_slice(4, &.sort.should(eq([0, 1, 2, 3])))
      picks.each_cons(3, &.uniq.size.should(eq(3)))
      run_pattern(steps, 1024).should eq(picks)
      run_pattern(steps.copy_with(cooldown_seconds: 0.0)).first(20).should eq(picks)
    end

    it "caps the window at the remaining choices without losing the saved preference" do
      steps = group("weighted_no_repeat", 100, 3)
      steps.to_json_any["avoid_last"].as_i.should eq(100)
      run_pattern(steps).each_cons(3, &.sort.should(eq([0, 1, 2])))
      run_pattern(group("shuffle", 100, 1)).should eq(Array.new(40, 0))
    end

    it "rejects malformed window sizes and omits the legacy default" do
      group("weighted_no_repeat").to_json_any["avoid_last"]?.should be_nil
      [0, -1, 1.25, "2", nil, 2147483648_i64].each do |bad|
        expect_raises(ArgumentError, /avoid_last/) { group("random", bad) }
      end
    end
  end
end
