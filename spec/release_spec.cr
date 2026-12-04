require "spec"
require "../src/garnet-audio/plugin"

# A 16-bit stereo PCM WAV holding *frames* frames of silence.
private def wav(frames = 4800, rate = 48_000) : Bytes
  data = frames * 4
  io = IO::Memory.new
  io << "RIFF"
  io.write_bytes((36 + data).to_u32, IO::ByteFormat::LittleEndian)
  io << "WAVEfmt "
  io.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(1_u16, IO::ByteFormat::LittleEndian) # PCM
  io.write_bytes(2_u16, IO::ByteFormat::LittleEndian) # stereo
  io.write_bytes(rate.to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes((rate * 4).to_u32, IO::ByteFormat::LittleEndian)
  io.write_bytes(4_u16, IO::ByteFormat::LittleEndian)
  io.write_bytes(16_u16, IO::ByteFormat::LittleEndian)
  io << "data"
  io.write_bytes(data.to_u32, IO::ByteFormat::LittleEndian)
  io.write(Bytes.new(data))
  io.to_slice
end

# Opens streamed voices (native decoders) on mixers that are then dropped
# without `close`. Runs in a proc so no stack slot keeps them alive.
private def drop_streams(source : Garnet::Content::Source, count = 64) : Nil
  make = -> do
    count.times do
      mixer = Garnet::Audio::Mixer.new
      mixer.play_stream(source)
    end
    nil
  end
  make.call
end

describe "native release" do
  it "closes a stream explicitly without leaving work for the finalizer" do
    # Flush anything earlier specs left for the collector.
    Thread.new("collector") { 3.times { GC.collect } }.join
    queue = Garnet::ReleaseQueue.current
    queue.drain
    make = -> do
      32.times do
        mixer = Garnet::Audio::Mixer.new
        mixer.play_stream(Garnet::Content::MemorySource.new(wav))
        mixer.close
      end
      nil
    end
    make.call
    Thread.new("collector") { 3.times { GC.collect } }.join
    queue.size.should eq(0)
  end

  it "defers a dropped stream's decoder close from a collection on another thread to the mixer owner" do
    source = Garnet::Content::MemorySource.new(wav)
    queue = Garnet::ReleaseQueue.current
    queue.drain
    released = queue.released
    failures = queue.failures
    drop_streams(source)
    Thread.new("collector") { 3.times { GC.collect } }.join
    # The finalizers ran on the collector thread but closed nothing there.
    queue.released.should eq(released)
    queued = queue.size
    queued.should be > 0
    Garnet::ReleaseQueue.drain_current.should eq(queued)
    queue.released.should eq(released + queued)
    queue.failures.should eq(failures)
  end

  it "defers a dropped device's close to its owner thread" do
    queue = Garnet::ReleaseQueue.current
    queue.drain
    opened = Atomic(Int32).new(0)
    make = -> do
      4.times do
        Garnet::Audio::Device.new(capacity: 1024)
        opened.add(1)
      end
      nil
    end
    begin
      make.call
    rescue Garnet::Audio::Error
      # No audio hardware (CI): the stream spec above covers the release path.
    end
    next if opened.get == 0
    Thread.new("collector") { 3.times { GC.collect } }.join
    queued = queue.size
    queued.should be > 0
    Garnet::ReleaseQueue.drain_current.should eq(queued)
  end

  it "drains the mixer thread's release queue every tick" do
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    output = world.resource(Garnet::Audio::Output)
    source = Garnet::Content::MemorySource.new(wav)
    ready = Atomic(Bool).new(false)
    holder = [] of Thread
    # Runs on the mixer thread: these mixers (and their decoders) belong to it.
    output.send do |_|
      holder << Thread.current
      drop_streams(source)
      ready.set(true, :release)
    end
    world.frame(0_f32)
    deadline = Time.instant + 3.seconds
    until ready.get(:acquire) || Time.instant > deadline
      sleep 5.milliseconds
    end
    ready.get(:acquire).should be_true
    audio_thread = holder.first
    audio_thread.should_not be(Thread.current)
    audio = Garnet::ReleaseQueue.for(audio_thread)
    main = Garnet::ReleaseQueue.current
    main.drain
    main_released = main.released
    # Collect on the World thread: the finalizers only enqueue for the owner.
    3.times { GC.collect }
    # The mixer thread drains on its own ticks, with no frames or commands.
    until (audio.released > 0 && audio.empty?) || Time.instant > deadline
      sleep 10.milliseconds
    end
    audio.released.should be > 0
    audio.empty?.should be_true
    audio.failures.should eq(0)
    main.released.should eq(main_released)
    world.close
  end

  it "retires the mixer thread's release queue when the output closes" do
    before = Garnet::ReleaseQueue.registered
    world = Garnet::World.new
    world.add_plugin(Garnet::Audio::Plugin.new(device: true))
    output = world.resource(Garnet::Audio::Output)
    holder = [] of Thread
    released = Atomic(Int32).new(0)
    ready = Atomic(Bool).new(false)
    output.send do |_|
      holder << Thread.current
      # A release the mixer thread still owes when it exits.
      Garnet::ReleaseQueue.current.enqueue { released.add(1); nil }
      ready.set(true, :release)
    end
    world.frame(0_f32)
    deadline = Time.instant + 3.seconds
    until ready.get(:acquire) || Time.instant > deadline
      sleep 5.milliseconds
    end
    ready.get(:acquire).should be_true
    world.close
    released.get.should eq(1)
    Garnet::ReleaseQueue.for(holder.first).retired?.should be_true
    Garnet::ReleaseQueue.registered.should be <= before + 1
  end
end
