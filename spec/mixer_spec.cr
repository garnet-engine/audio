require "spec"
require "../src/garnet-audio"

alias Audio = Garnet::Audio

describe Audio::Mixer do
  it "renders immutable stereo sound through a bus at the requested sample frame" do
    input = Slice[1_f32, -1_f32, 0.5_f32, 0.25_f32]
    sound = Audio::Sound.new(input)
    input.fill(0_f32)
    mixer = Audio::Mixer.new
    group = mixer.bus(gain: 0.5_f32)
    voice = mixer.play(sound, bus: group, gain: 0.5_f32, at: 1_u64)

    output = Slice(Float32).new(8)
    mixer.render(output)
    output.to_a.should eq([0_f32, 0_f32, 0.25_f32, -0.25_f32, 0.125_f32, 0.0625_f32, 0_f32, 0_f32])
    mixer.sample_clock.should eq(4_u64)
    mixer.drain_events.should eq([Audio::Completion.new(voice, :finished, 3_u64)])
    expect_raises(Audio::Error) { mixer.stop(voice) }
  end

  it "wraps loop points, applies pitch, and supports indexed seek" do
    sound = Audio::Sound.new(Slice[0_f32, 0_f32, 0.5_f32, 0.5_f32, 1_f32, 1_f32, -1_f32, -1_f32])
    mixer = Audio::Mixer.new
    voice = mixer.play(sound, pitch: 2_f32, loop_frames: {1, 3})
    output = Slice(Float32).new(6)
    mixer.render(output)
    output.to_a.should eq([0_f32, 0_f32, 1_f32, 1_f32, 1_f32, 1_f32])
    mixer.seek(voice, 1)
    mixer.pan(voice, 1_f32)
    mixer.render(output)
    output.to_a.should eq([0_f32, 0.5_f32, 0_f32, 0.5_f32, 0_f32, 0.5_f32])
    mixer.stop(voice)
    mixer.drain_events.should eq([Audio::Completion.new(voice, :stopped, 6_u64)])
    expect_raises(Audio::Error) { Audio::Mixer.new.stop(voice) }
  end
end

private def mono_wave : Bytes
  io = IO::Memory.new
  le = IO::ByteFormat::LittleEndian
  io << "RIFF"
  io.write_bytes(40_u32, le)
  io << "WAVEfmt "
  io.write_bytes(16_u32, le)
  io.write_bytes(1_u16, le)
  io.write_bytes(1_u16, le)
  io.write_bytes(48_000_u32, le)
  io.write_bytes(96_000_u32, le)
  io.write_bytes(2_u16, le)
  io.write_bytes(16_u16, le)
  io << "data"
  io.write_bytes(4_u32, le)
  io.write_bytes(16_384_i16, le)
  io.write_bytes(-16_384_i16, le)
  io.to_slice
end

describe Audio::Sound do
  it "decodes a mono WAV into bounded stereo PCM" do
    sound = Audio::Sound.decode(mono_wave, max_frames: 2)
    sound.frames.should eq(2)
    mixer = Audio::Mixer.new
    mixer.play(sound)
    output = Slice(Float32).new(4)
    mixer.render(output)
    output.to_a.should eq([0.5_f32, 0.5_f32, -0.5_f32, -0.5_f32])
    expect_raises(Audio::Error) { Audio::Sound.decode(mono_wave, max_frames: 1) }
    expect_raises(Audio::Error) { Audio::Sound.decode(Bytes[1, 2, 3]) }
  end

  it "loads from a content source and registers a default importer" do
    Audio::Sound.load(Garnet::Content::MemorySource.new(mono_wave)).frames.should eq(2)
    expect_raises(Audio::Error) { Audio::Sound.load(Garnet::Content::MemorySource.new(mono_wave), max_frames: 1) }
    importer = Garnet::Content::Importer.default?("sound").should_not be_nil
    importer.extensions.should contain(".wav")
  end
end

it "streams a file through the mixer with bounded buffering and looping" do
  file = File.tempfile(".wav") { |io| io.write(mono_wave) }
  mixer = Audio::Mixer.new
  bus = mixer.bus(gain: 0.5_f32)
  voice = mixer.play_stream(file.path, bus: bus, loop: true, buffer_frames: 1)
  output = Slice(Float32).new(6)
  mixer.render(output)
  output.to_a.should eq([0.25_f32, 0.25_f32, -0.25_f32, -0.25_f32, 0.25_f32, 0.25_f32])
  mixer.stop(voice)
  mixer.drain_events.should eq([Audio::Completion.new(voice, :stopped, 3_u64)])
ensure
  mixer.try &.close
  file.try &.delete
end

it "validates long streams on import without raising the in-memory sound limit" do
  recording = Audio::Recording.new(8000, 1)
  recording.append(Slice(Float32).new(61 * 8000, 0.25_f32))
  file = IO::Memory.new
  recording.write_wav(file)
  source = Garnet::Content::MemorySource.new(file.to_slice)
  importer = Garnet::Content::Importer.default?("sound") || fail "Missing sound importer"
  output = IO::Memory.new
  importer.import(source, importer.default_settings, output)
  output.to_slice.should eq(file.to_slice)
  expect_raises(Audio::Error) { Audio::Sound.load(source) }
  invalid = Garnet::Content::MemorySource.new(Bytes[1, 2, 3])
  expect_raises(Audio::Error) { importer.import(invalid, importer.default_settings, IO::Memory.new) }
end

it "limits streams to a half-open region, including exact block boundaries and repeated seeks" do
  mixer = Audio::Mixer.new
  expect_raises(ArgumentError) { Audio::StreamRegion.new(-1, 1) }
  expect_raises(ArgumentError) { Audio::StreamRegion.new(1, 1) }
  region = Audio::StreamRegion.new(1, 2)
  voice = mixer.play_stream(IO::Memory.new(mono_wave), region: region, loop: true)
  output = Slice(Float32).new(10)
  mixer.render(output)
  output.all?(&.==(-0.5_f32)).should be_true
  expect_raises(ArgumentError) { mixer.seek(voice, 0) }
  expect_raises(ArgumentError) { mixer.seek(voice, 2) }
  mixer.seek(voice, 1)
  mixer.stop(voice, notify: false)
  clip = Garnet::Content::MemorySource.new(mono_wave)
  once = mixer.play_stream(clip, region: Audio::StreamRegion.new(0, 1))
  mixer.render(output[0, 2])
  output.first.should eq(0.5_f32)
  mixer.drain_events.should eq([Audio::Completion.new(once, :finished, 6_u64)])
ensure
  mixer.try(&.close)
end

it "applies the same occlusion to streaming and decoded audio across refills" do
  decoded = Audio::Mixer.new
  stream = Audio::Mixer.new
  sound = Audio::Sound.decode(mono_wave)
  left = decoded.play(sound, loop_frames: {0, 2})
  right = stream.play_stream(IO::Memory.new(mono_wave), loop: true, buffer_frames: 1)
  a = Slice(Float32).new(32)
  b = Slice(Float32).new(32)
  {0.0, 0.8, 0.0}.each do |amount|
    decoded.set_occlusion(left, amount, Audio::Tween.linear(0.0002))
    stream.set_occlusion(right, amount, Audio::Tween.linear(0.0002))
    decoded.render(a)
    stream.render(b)
    b.should eq(a)
  end
ensure
  decoded.try(&.close)
  stream.try(&.close)
end

it "streams memory and file content sources through the mixer" do
  mixer = Audio::Mixer.new
  voice = mixer.play_stream(Garnet::Content::MemorySource.new(mono_wave), loop: true, buffer_frames: 1)
  output = Slice(Float32).new(6)
  mixer.render(output)
  output.to_a.should eq([0.5_f32, 0.5_f32, -0.5_f32, -0.5_f32, 0.5_f32, 0.5_f32])
  mixer.stop(voice)

  file = File.tempfile(".wav") { |io| io.write(mono_wave) }
  source = Garnet::Content::FileSource.new(file.path)
  mixer.play_stream(source, gain: 0.5_f32)
  output.fill(0_f32)
  mixer.render(output)
  output.to_a.should eq([0.25_f32, 0.25_f32, -0.25_f32, -0.25_f32, 0_f32, 0_f32])
  File.write(file.path, "changed")
  expect_raises(Garnet::Content::ChangedSource) { mixer.play_stream(source) }
  expect_raises(Audio::Error) { mixer.play_stream(Garnet::Content::MemorySource.new(Bytes[1, 2, 3])) }
ensure
  mixer.try &.close
  file.try &.delete
end

it "roots audio errors in Garnet::Error" do
  Audio::Error.new.should be_a(Garnet::Error)
end

describe "Kino PCM decoding integration (all audio formats)" do
  it "decodes and streams all Kino audio formats over IO into Garnet::Audio::Sound and Mixer" do
    samples = Slice(Float32).new(9600) do |idx|
      (Math.sin(2.0 * Math::PI * 440.0 * (idx // 2) / 48_000.0) * 0.5).to_f32
    end

    [
      Kino::Audio::Format::WAV,
      Kino::Audio::Format::AIFF,
      Kino::Audio::Format::CAF,
      Kino::Audio::Format::FLAC,
      Kino::Audio::Format::MP3,
      Kino::Audio::Format::OggVorbis,
      Kino::Audio::Format::OggOpus,
      Kino::Audio::Format::AAC,
      Kino::Audio::Format::MP4,
    ].each do |fmt|
      encoded = Kino::Audio.encode(fmt, samples, sample_rate: 48_000, channels: 2)
      sound = Audio::Sound.decode(IO::Memory.new(encoded, writeable: false))
      sound.frames.should be >= 4000

      mixer = Audio::Mixer.new
      voice = mixer.play_stream(IO::Memory.new(encoded, writeable: false), loop: false, buffer_frames: 512)
      out_pcm = Slice(Float32).new(9600)
      mixer.render(out_pcm)
      out_pcm.any? { |sample| sample.abs > 0.05_f32 }.should be_true
      mixer.stop(voice)
      mixer.close
    end
  end
end

describe "Stream pitch" do
  it "matches PCM through single-frame refills, loop seams, pitch ramps, filters, seek and pitch binding" do
    decoded = Audio::Mixer.new
    stream = Audio::Mixer.new
    sound = Audio::Sound.decode(mono_wave)
    left = decoded.play(sound, loop_frames: {0, 2}, at: 2_u64)
    right = stream.play_stream(IO::Memory.new(mono_wave), loop: true, buffer_frames: 1, at: 2_u64)
    render = ->(frames : Int32) do
      a = Slice(Float32).new(frames * 2)
      b = Slice(Float32).new(frames * 2)
      decoded.render(a)
      stream.render(b)
      b.each_with_index { |sample, index| sample.should be_close(a[index], 1e-5) }
    end
    render.call(5)
    decoded.pitch(left, 0.5)
    stream.pitch(right, 0.5)
    render.call(3)
    { {decoded, left}, {stream, right} }.each do |mixer, voice|
      mixer.set_pitch(voice, 2.5, Audio::Tween.linear(0.0005))
      mixer.set_occlusion(voice, 0.6, Audio::Tween.linear(0.0003))
      mixer.set_pan(voice, -0.6, Audio::Tween.linear(0.0004))
    end
    render.call(7)
    render.call(49)
    { {decoded, left}, {stream, right} }.each do |mixer, voice|
      mixer.seek(voice, 1)
      mixer.bind_voice_pitch(voice, mixer.add_tweener(0.75), Audio::ModulatorMapping.new(0.5, 2.0, 0.5, 2.0))
    end
    render.call(29)
  ensure
    decoded.try(&.close)
    stream.try(&.close)
  end
end

it "interpolates only inside a pitched region, releases at its exact end and clears lookahead on seek" do
  recording = Audio::Recording.new(48000, 2)
  recording.append(Slice[1_f32, 1_f32, 0.25_f32, -0.25_f32, 0.75_f32, -0.75_f32, 1_f32, 1_f32])
  encoded = IO::Memory.new
  recording.write_wav(encoded, bits: 32)
  source = Garnet::Content::MemorySource.new(encoded.to_slice)
  mixer = Audio::Mixer.new
  region = Audio::StreamRegion.new(1, 3)
  expect_raises(ArgumentError) { mixer.play_stream(source, pitch: Float64::NAN) }
  voice = mixer.play_stream(source, pitch: 0.5, buffer_frames: 1, region: region)
  output = Slice(Float32).new(8)
  mixer.render(output[0, 2])
  mixer.seek(voice, 1)
  mixer.render(output)
  output.should eq(Slice[0.25_f32, -0.25_f32, 0.5_f32, -0.5_f32, 0.75_f32, -0.75_f32, 0.75_f32, -0.75_f32])
  mixer.drain_events.should eq([Audio::Completion.new(voice, :finished, 5_u64)])
  mixer.play_stream(source, pitch: 0.5, region: region, loop: true)
  mixer.render(output)
  output[6..].should eq(Slice[0.5_f32, -0.5_f32])
ensure
  mixer.try(&.close)
end
