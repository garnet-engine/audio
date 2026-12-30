require "spec"
require "../src/garnet-audio"

module PlaylistSpec
  alias A = Garnet::Audio
  alias Section = A::MusicSection

  def self.files(&)
    files = {} of String => A::MusicStream
    paths = [] of String
    {"a" => 0.25_f32, "b" => -0.5_f32}.each do |name, level|
      path = File.tempname("section", ".wav")
      paths << path
      wav = A::Recording.new(24000, 1)
      wav.append(Slice(Float32).new(24000) { |i| i < 6000 ? 0_f32 : level })
      wav.write_wav(path)
      files[name] = A::MusicStream.measure(path)
    end
    yield files
  ensure
    paths.try(&.each { |path| File.delete?(path) })
  end

  def self.parts
    [Section.new("Intro", "a", 120.0, 0.5, 1.0), Section.new("Main", "b", 240.0, 1.0, 1.0)]
  end

  def self.render(mixer, frames)
    pcm = Slice(Float32).new(frames * 2)
    mixer.render(pcm)
    pcm
  end

  describe A::PlaylistSource do
    it "switches at the exact frame across tempo changes and offsets regardless of block size" do
      files do |streams|
        playlist = A::MusicPlaylist.from_json_any(A::MusicPlaylist.new(parts).to_json_any)
        playlist.sections.should eq(parts)
        whole = A::Mixer.new
        divided = A::Mixer.new
        [whole, divided].each { |mixer| mixer.play_source(A::PlaylistSource.new(playlist, streams)) }
        expected = render(whole, 37000)
        expected[0].should be_close(0.25, 0.001)
        expected[47998].should be_close(0.25, 0.001)
        expected[48000].should be_close(-0.5, 0.001)
        expected[71998].should be_close(-0.5, 0.001)
        expected[72000].should eq(0_f32)
        offset = 0
        [23999, 2, 12999].each do |count|
          render(divided, count).should eq(expected[offset, count * 2])
          offset += count * 2
        end
        divided.voice_count.should eq(0)
        divided.drain_events.first.sample_frame.should eq(36000)
      end
    end

    it "retargets and cancels jumps on the outgoing grid, wraps and releases one voice" do
      files do |streams|
        list = parts
        list[0] = Section.new("Intro", "a", 240.0)
        mixer = A::Mixer.new
        source = A::PlaylistSource.new(A::MusicPlaylist.new(list, true), streams, beats_per_bar: 2)
        voice = mixer.play_source(source)
        render(mixer, 500)
        source.queue("Intro", "beat")
        source.remaining.should eq(11500)
        source.cancel_jump
        source.remaining.should eq(47500)
        source.queue("Intro")
        source.queue("Main", "bar")
        source.queued.try(&.name).should eq("Main")
        pcm = render(mixer, 35501)
        pcm[46998].should be_close(0.25, 0.001)
        pcm[47000].should be_close(-0.5, 0.001)
        pcm[71000].should eq(0_f32)
        source.current.name.should eq("Intro")
        source.position.should eq(1)
        mixer.stop(voice)
        source.finished?.should be_true
        mixer.voice_count.should eq(0)
      end
    end

    it "carries partial frames across repeated sections sharing a single recording" do
      files do |streams|
        a = Section.new("A", "a", 120.0, 0.5, 100.5 / 24000)
        b = Section.new("B", "a", 120.0, 0.0, 101.0 / 24000)
        list = A::MusicPlaylist.new([a, b], true)
        list.sounds.should eq(["a"])
        source = A::PlaylistSource.new(list, streams)
        mixer = A::Mixer.new
        mixer.play_source(source)
        pcm = render(mixer, 20150)
        pcm[0].should be_close(0.25, 0.001)
        pcm[202].should eq(0_f32)
        source.current.name.should eq("A")
        source.position.should eq(0)
        mixer.close
        source.finished?.should be_true
      end
    end

    it "round trips optional playlists without adding one to a stem-only asset" do
      stem = A::MusicStem.new("pad", "a")
      music = A::AdaptiveMusic.new(120.0, stems: [stem],
        states: {"default" => A::MusicState.new("default", {"pad" => 1_f32})})
      data = music.to_json_any
      data["playlist"]?.should be_nil
      data.as_h["playlist"] = A::MusicPlaylist.new(parts, true).to_json_any
      loaded = A::AdaptiveMusic.from_json(data)
      loaded.to_json_any.should eq(data)
      loaded.playlist.try(&.loop?).should be_true
    end

    it "rejects duplicate names, invalid timing and ranges beyond the measured recording" do
      expect_raises(ArgumentError) { A::MusicPlaylist.new(parts + parts) }
      expect_raises(ArgumentError) { A::MusicPlaylist.new([parts.first.copy_with(bpm: 0.0)]) }
      files do |streams|
        [parts.first.copy_with(entry_beats: 2.0), parts.first.copy_with(length_beats: 3.0)].each do |bad|
          expect_raises(ArgumentError) { A::PlaylistSource.new(A::MusicPlaylist.new([bad]), streams) }
        end
      end
    end
  end
end
