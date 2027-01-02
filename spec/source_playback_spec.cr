require "spec"
require "../src/garnet-audio"

private class PausingSource < Garnet::Audio::SoundSource
  getter reads = 0
  getter closes = 0
  property? paused = true

  def render(output : Slice(Float32), sample_rate : Int32) : Int32
    @reads += 1
    raise "Polled a stalled source repeatedly" if @reads > 2 && paused?
    return 0 if @reads > 1 && paused?
    output[0] = @reads == 1 ? 0.25_f32 : 0.75_f32
    output[1] = -output[0]
    1
  end

  def finished? : Bool
    !paused? && @reads >= 3
  end

  def close : Nil
    @closes += 1
  end
end

describe Garnet::Audio::Mixer do
  it "resumes a starved pitched source on the next block and closes it at the exact end" do
    mixer = Garnet::Audio::Mixer.new(48_000)
    source = PausingSource.new
    voice = mixer.play_source(source, pitch: 0.5_f32)
    expect_raises(Garnet::Audio::Error, "does not support seeking") { mixer.seek(voice, 0) }
    samples = Slice(Float32).new(8, 1_f32)
    mixer.render(samples)
    source.reads.should eq(2)
    samples.all?(&.zero?).should be_true
    mixer.active?(voice).should be_true
    source.paused = false
    mixer.render(samples)
    samples.to_a.should eq([0.25_f32, -0.25_f32, 0.5_f32, -0.5_f32, 0.75_f32, -0.75_f32, 0.75_f32, -0.75_f32])
    mixer.drain_events.should eq([Garnet::Audio::Completion.new(voice, Garnet::Audio::CompletionKind::Finished, 8_u64)])
    source.closes.should eq(1)
  end
end
