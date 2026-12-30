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

    it "overlaps the outgoing tail in its own tempo with sample-identical split renders" do
      files do |streams|
        sections = parts
        sections[0] = sections.first.copy_with(fade_beats: 0.25, curve: "linear")
        list = A::MusicPlaylist.from_json_any(A::MusicPlaylist.new(sections).to_json_any)
        list.sections.should eq(sections)
        whole = A::Mixer.new
        divided = A::Mixer.new
        source = A::PlaylistSource.new(list, streams)
        source.remaining.should eq(18000)
        divided.play_source(source)
        whole.play_source(A::PlaylistSource.new(list, streams))
        expected = render(whole, 30001)
        expected[36000].should be_close(0.25, 0.001)
        expected[42000].should be_close(-0.125, 0.001)
        expected[48000].should be_close(-0.5, 0.001)
        whole.drain_events.first.sample_frame.should eq(30000)
        offset = 0
        [17999, 1, 37, 2800, 3162, 2, 6000].each do |frames|
          render(divided, frames).should eq(expected[offset, frames * 2])
          offset += frames * 2
          if offset == 36000
            source.outgoing.try(&.name).should eq("Intro")
            source.current.name.should eq("Main")
            source.fade_remaining.should eq(6000)
          end
        end
        source.finished?.should be_true
        source.outgoing.should be_nil
      end
    end

    it "uses the queued beat for equal-power fades and lets a running fade finish before another jump" do
      files do |streams|
        sections = parts
        sections[0] = Section.new("Intro", "a", 240.0, 1.0, 3.0, 0.5)
        sections[1] = Section.new("Main", "b", 480.0, 2.0, 4.0, 1.0)
        mixer = A::Mixer.new
        source = A::PlaylistSource.new(A::MusicPlaylist.new(sections), streams)
        mixer.play_source(source)
        source.queue("Main", "beat")
        source.remaining.should eq(12000)
        source.cancel_jump
        source.remaining.should eq(30000)
        source.queue("Main", "beat")
        render(mixer, 15000)
        source.fade_remaining.should eq(3000)
        source.queue("Intro", "beat")
        source.remaining.should eq(3000)
        pcm = render(mixer, 3000)
        pcm[0].should be_close(-0.25 / ::Math.sqrt(2.0), 0.001)
        source.current.name.should eq("Intro")
        source.outgoing.try(&.name).should eq("Main")
        render(mixer, 6001)[12000].should be_close(0.25, 0.001)
        mixer.close
      end
    end

    it "keeps separate cursors across same-file overlaps and repeated wraps" do
      files do |streams|
        a = Section.new("A", "a", 120.0, 0.5, 0.25, 0.125, "linear")
        b = a.copy_with(name: "B", entry_beats: 0.0)
        source = A::PlaylistSource.new(A::MusicPlaylist.new([a, b], true), streams)
        mixer = A::Mixer.new
        mixer.play_source(source)
        pcm = render(mixer, 15001)
        [4500, 7500, 10500, 13500].each { |frame| pcm[2 * frame].should be_close(0.125, 0.001) }
        pcm[12000].should eq(0_f32)
        pcm[18000].should be_close(0.25, 0.001)
        mixer.voice_count.should eq(1)
        mixer.close
        source.fade_remaining.should eq(0)
      end
    end

    it "rounds the section handoff once across repeated fractional fades" do
      files do |streams|
        section = parts.first.copy_with(length_beats: 100.5 / 24000, fade_beats: 10.5 / 24000)
        source = A::PlaylistSource.new(A::MusicPlaylist.new([section], true), streams)
        mixer = A::Mixer.new
        mixer.play_source(source)
        render(mixer, 9000)
        source.position.should eq(0)
        source.remaining.should eq(90)
        mixer.close
      end
    end

    it "holds a late beat request until the end and shortens a restored automatic fade" do
      files do |streams|
        sections = parts
        sections[0] = sections.first.copy_with(fade_beats: 0.25)
        source = A::PlaylistSource.new(A::MusicPlaylist.new(sections), streams)
        mixer = A::Mixer.new
        mixer.play_source(source)
        source.queue("Main", "beat")
        source.remaining.should eq(24000)
        render(mixer, 23000)
        source.cancel_jump
        source.remaining.should eq(1)
        render(mixer, 1)
        source.fade_frames.should eq(999)
        mixer.close
      end
    end

    it "bounds oversized fades on short clips and rejects invalid settings" do
      expect_raises(ArgumentError) { A::MusicPlaylist.new([parts.first.copy_with(fade_beats: -1.0)]) }
      expect_raises(ArgumentError) { A::MusicPlaylist.new([parts.first.copy_with(curve: "unknown")]) }
      files do |streams|
        a = parts.first.copy_with(length_beats: 4.0 / 24000, fade_beats: 8.0)
        b = parts.last.copy_with(length_beats: 3.0 / 12000)
        source = A::PlaylistSource.new(A::MusicPlaylist.new([a, b]), streams)
        source.remaining.should eq(2)
        mixer = A::Mixer.new
        mixer.play_source(source)
        render(mixer, 10)
        mixer.drain_events.first.sample_frame.should eq(5)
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
