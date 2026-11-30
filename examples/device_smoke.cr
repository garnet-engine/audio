require "garnet-audio"

alias A = Garnet::Audio
mixer = A::Mixer.new
samples = Slice(Float32).new(2_400 * 2) do |index|
  t = index // 2
  (Math.sin(2 * Math::PI * 440 * t / mixer.sample_rate) * (1 - t / 2400.0) * 0.035).to_f32
end
voice = mixer.play(A::Sound.new(samples))
device = A::Device.new
begin
  device.pump(mixer)
  device.start
  deadline = Time.instant + 1.second
  while device.stats.consumed_frames < 2400 && Time.instant < deadline
    device.pump(mixer)
    sleep 4.milliseconds
  end
  device.stop
  stopped = device.stats
  unless stopped.consumed_frames >= 2400 && mixer.drain_events.any? { |event| event.voice == voice && event.kind.finished? }
    raise "Native audio did not consume the test voice"
  end
  sleep 20.milliseconds
  raise "Audio callback advanced after device stop" unless device.stats == stopped
  puts "Native playback consumed #{stopped.consumed_frames} frames, with #{stopped.underrun_frames} underrun frames"
ensure
  device.close
end
