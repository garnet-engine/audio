require "spec"
require "../src/garnet-audio"

private def tone(frames : Int32, channels : Int32, amplitude : Float32) : Slice(Float32)
  Slice(Float32).new(frames * channels) do |index|
    frame = index // channels
    (amplitude * Math.sin(2 * Math::PI * 440 * frame / 48_000)).to_f32
  end
end

private def wait_until(timeout = 3.seconds, &) : Bool
  deadline = Time.instant + timeout
  until yield
    return false if Time.instant > deadline
    Thread.sleep(5.milliseconds)
  end
  true
end

private def check_system_devices(devices : Array(Garnet::Audio::DeviceInfo)) : Nil
  devices.each do |device|
    device.id.backend.should eq(Garnet::Audio::Backend::System)
    device.formats.each(&.channels.should(be >= 0))
  end
  devices.count(&.default?).should be <= 1
end

describe Garnet::Audio::Capture do
  describe "ring" do
    it "delivers injected frames in order and drains to empty" do
      capture = Garnet::Audio::Capture.headless(channels: 2, capacity: 1024)
      begin
        capture.start
        input = Slice(Float32).new(600) { |index| index.to_f32 / 1000 }
        capture.inject(input).should eq(300)
        capture.available_frames.should eq(300)
        output = Slice(Float32).new(400)
        capture.read(output).should eq(200)
        output.should eq(input[0, 400])
        capture.read(output).should eq(100)
        output[0, 200].should eq(input[400, 200])
        capture.available_frames.should eq(0)
        capture.read(output).should eq(0)
      ensure
        capture.close
      end
    end

    it "wraps around the ring across many writes and reads" do
      capture = Garnet::Audio::Capture.headless(channels: 1, capacity: 256)
      begin
        capture.start
        output = Slice(Float32).new(100)
        next_value = 0
        expected = 0
        40.times do
          block = Slice(Float32).new(100) { |index| (next_value + index).to_f32 }
          next_value += 100
          capture.inject(block).should eq(100)
          capture.read(output).should eq(100)
          output.each do |sample|
            sample.should eq(expected.to_f32)
            expected += 1
          end
        end
        capture.stats.should eq(Garnet::Audio::CaptureStats.new(4000_u64, 0_u64))
      ensure
        capture.close
      end
    end

    it "counts frames that do not fit as overrun and keeps the oldest" do
      capture = Garnet::Audio::Capture.headless(channels: 1, capacity: 256)
      begin
        capture.start
        capture.inject(Slice(Float32).new(200, 0.25_f32)).should eq(200)
        capture.inject(Slice(Float32).new(100, 0.5_f32)).should eq(56)
        capture.stats.should eq(Garnet::Audio::CaptureStats.new(300_u64, 44_u64))
        output = Slice(Float32).new(256)
        capture.read(output).should eq(256)
        output[199].should eq(0.25_f32)
        output[200].should eq(0.5_f32)
      ensure
        capture.close
      end
    end

    it "rejects partial frames" do
      capture = Garnet::Audio::Capture.headless(channels: 2)
      begin
        capture.start
        expect_raises(ArgumentError) { capture.inject(Slice(Float32).new(3)) }
        expect_raises(ArgumentError) { capture.read(Slice(Float32).new(5)) }
      ensure
        capture.close
      end
    end
  end

  describe "metering" do
    it "reports peak and RMS per window and resets between reads" do
      capture = Garnet::Audio::Capture.headless(channels: 2, capacity: 8192)
      begin
        capture.start
        capture.inject(tone(4800, 2, 0.5_f32))
        meter = capture.meter
        meter.frames.should eq(4800)
        meter.peak.should be_close(0.5, 1e-3)
        meter.rms.should be_close(0.5 / Math.sqrt(2), 1e-3)
        meter.peak_db.should be_close(-6.02, 0.01)
        meter.clipped?.should be_false

        quiet = capture.meter
        quiet.frames.should eq(0)
        quiet.peak.should eq(0)
        quiet.rms.should eq(0)
        quiet.rms_db.should eq(-Float32::INFINITY)

        capture.inject(Slice(Float32).new(200, -1_f32))
        loud = capture.meter
        loud.peak.should eq(1)
        loud.rms.should be_close(1, 1e-6)
        loud.clipped?.should be_true
      ensure
        capture.close
      end
    end

    it "meters input even when the ring overruns" do
      capture = Garnet::Audio::Capture.headless(channels: 1, capacity: 256)
      begin
        capture.start
        capture.inject(Slice(Float32).new(1000, 0.1_f32)).should eq(256)
        meter = capture.meter
        meter.frames.should eq(1000)
        meter.rms.should be_close(0.1, 1e-6)
      ensure
        capture.close
      end
    end

    it "ignores nonfinite samples for the peak" do
      capture = Garnet::Audio::Capture.headless(channels: 1)
      begin
        capture.start
        capture.inject(Slice[0.25_f32, Float32::NAN, -0.5_f32, 0_f32])
        capture.meter.peak.should eq(0.5_f32)
      ensure
        capture.close
      end
    end
  end

  describe "lifecycle" do
    it "only accepts input while started and keeps queued frames when stopped" do
      capture = Garnet::Audio::Capture.headless
      begin
        capture.started?.should be_false
        capture.inject(Slice(Float32).new(64, 0.5_f32)).should eq(0)
        capture.stats.captured_frames.should eq(0)
        capture.start
        capture.start
        capture.started?.should be_true
        capture.inject(Slice(Float32).new(64, 0.5_f32)).should eq(64)
        capture.stop
        capture.started?.should be_false
        capture.inject(Slice(Float32).new(64, 0.5_f32)).should eq(0)
        capture.available_frames.should eq(64)
        capture.start
        capture.inject(Slice(Float32).new(64, 0.5_f32)).should eq(64)
        capture.available_frames.should eq(128)
      ensure
        capture.close
      end
      capture.closed?.should be_true
      capture.close
      expect_raises(Garnet::Audio::Error, /closed/) { capture.start }
    end

    it "belongs to its creating thread" do
      capture = Garnet::Audio::Capture.headless
      begin
        raised = Atomic(Bool).new(false)
        Thread.new do
          capture.start
        rescue Garnet::Audio::Error
          raised.set(true)
        end.join
        raised.get.should be_true
      ensure
        capture.close
      end
    end

    it "accepts injection only without a device" do
      capture = Garnet::Audio::Capture.new(backend: Garnet::Audio::Backend::Null)
      begin
        capture.headless?.should be_false
        capture.start
        expect_raises(Garnet::Audio::Error, /headless/) { capture.inject(Slice(Float32).new(4)) }
      ensure
        capture.close
      end
    end

    it "validates its format" do
      expect_raises(ArgumentError) { Garnet::Audio::Capture.headless(channels: 0) }
      expect_raises(ArgumentError) { Garnet::Audio::Capture.headless(capacity: 16) }
      expect_raises(ArgumentError) { Garnet::Audio::Capture.headless(sample_rate: 100) }
    end

    it "captures from the null backend's device in real time" do
      capture = Garnet::Audio::Capture.new(sample_rate: 44_100, channels: 2, capacity: 4096,
        backend: Garnet::Audio::Backend::Null)
      begin
        capture.sample_rate.should eq(44_100)
        capture.channels.should eq(2)
        capture.start
        wait_until { capture.available_frames >= 256 }.should be_true
        buffer = Slice(Float32).new(512)
        capture.read(buffer).should eq(256)
        buffer.all?(&.zero?).should be_true
        capture.meter.peak.should eq(0)
        capture.stop
        captured = capture.stats.captured_frames
        captured.should be > 0
        Thread.sleep(50.milliseconds)
        capture.stats.captured_frames.should eq(captured)
      ensure
        capture.close
      end
    end

    it "opens an enumerated device by id" do
      device = Garnet::Audio.capture_devices(Garnet::Audio::Backend::Null).first
      capture = Garnet::Audio::Capture.new(device.id)
      begin
        capture.channels.should eq(1)
        capture.sample_rate.should eq(Garnet::Audio::SAMPLE_RATE)
      ensure
        capture.close
      end
    end
  end
end

describe "Garnet::Audio device enumeration" do
  it "lists the null backend's devices and native formats" do
    devices = Garnet::Audio.capture_devices(Garnet::Audio::Backend::Null)
    devices.size.should eq(1)
    device = devices.first
    device.name.should eq("NULL Capture Device")
    device.default?.should be_true
    device.id.backend.should eq(Garnet::Audio::Backend::Null)
    device.formats.should eq([Garnet::Audio::DeviceFormat.new(Garnet::Audio::SampleFormat::Any, 0, 0, false)])

    playback = Garnet::Audio.playback_devices(Garnet::Audio::Backend::Null)
    playback.map(&.name).should eq(["NULL Playback Device"])
    playback.first.id.should eq(device.id)
  end

  it "lists system devices without opening them" do
    check_system_devices(Garnet::Audio.capture_devices)
    check_system_devices(Garnet::Audio.playback_devices)
  end
end

describe Garnet::Audio::Recording do
  it "pulls a capture's ring up to its frame limit" do
    capture = Garnet::Audio::Capture.headless(channels: 2, capacity: 2048)
    begin
      recording = Garnet::Audio::Recording.new(capture, max_frames: 1000)
      capture.start
      capture.inject(tone(800, 2, 0.5_f32))
      recording.pull(capture).should eq(800)
      capture.inject(tone(800, 2, 0.5_f32))
      recording.pull(capture).should eq(200)
      recording.full?.should be_true
      recording.frames.should eq(1000)
      capture.available_frames.should eq(600)
      recording.duration.total_seconds.should be_close(1000 / 48_000, 1e-6)
    ensure
      capture.close
    end
  end

  it "round-trips through 16-bit and float WAV" do
    recording = Garnet::Audio::Recording.new(48_000, 1)
    recording.append(tone(4800, 1, 0.5_f32))
    {16, 32}.each do |bits|
      io = IO::Memory.new
      recording.write_wav(io, bits)
      bytes = io.to_slice
      String.new(bytes[0, 4]).should eq("RIFF")
      IO::ByteFormat::LittleEndian.decode(UInt32, bytes[4, 4]).should eq(bytes.size - 8)
      sound = Garnet::Audio::Sound.decode(bytes)
      sound.frames.should eq(4800)
      left = sound.samples[2400]
      left.should be_close(recording.samples[1200], bits == 16 ? 1e-4 : 1e-7)
      sound.samples[2401].should eq(left)
    end
  end

  it "writes a WAV file to disk" do
    recording = Garnet::Audio::Recording.new(16_000, 2)
    recording.append(Slice[0.5_f32, -0.5_f32, 2_f32, Float32::NAN])
    path = File.tempname("capture", ".wav")
    begin
      recording.write_wav(path)
      bytes = File.read(path).to_slice
      bytes.size.should eq(44 + 8)
      IO::ByteFormat::LittleEndian.decode(UInt32, bytes[24, 4]).should eq(16_000)
      IO::ByteFormat::LittleEndian.decode(Int16, bytes[48, 2]).should eq(32_767)
      IO::ByteFormat::LittleEndian.decode(Int16, bytes[50, 2]).should eq(0)
    ensure
      File.delete?(path)
    end
  end

  it "converts to a stereo Sound" do
    mono = Garnet::Audio::Recording.new(48_000, 1)
    mono.append(Slice[0.25_f32, 1.5_f32])
    sound = mono.to_sound
    sound.frames.should eq(2)
    sound.samples[1].should eq(0.25_f32)
    sound.samples[2].should eq(1_f32)

    surround = Garnet::Audio::Recording.new(48_000, 3)
    surround.append(Slice[0.1_f32, 0.2_f32, 0.3_f32])
    surround.to_sound.samples[1].should eq(0.2_f32)

    expect_raises(Garnet::Audio::Error) { Garnet::Audio::Recording.new(48_000, 1).to_sound }
  end

  it "rejects mismatched captures and partial frames" do
    capture = Garnet::Audio::Capture.headless(channels: 2)
    begin
      expect_raises(ArgumentError) { Garnet::Audio::Recording.new(48_000, 1).pull(capture) }
      expect_raises(ArgumentError) { Garnet::Audio::Recording.new(48_000, 2).append(Slice(Float32).new(3)) }
      expect_raises(ArgumentError) { Garnet::Audio::Recording.new(48_000, 1).write_wav(IO::Memory.new, 24) }
    ensure
      capture.close
    end
  end
end
