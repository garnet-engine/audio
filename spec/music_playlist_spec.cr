require "spec"
require "../src/garnet-audio/plugin"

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

  def self.song(list, bus = "music")
    A::AdaptiveMusic.new(120.0, 2, bus,
      stems: [A::MusicStem.new("pad", "unused.wav")],
      states: {"default" => A::MusicState.new("default", {"pad" => 1_f32})}, playlist: list)
  end

  describe "Playlist game cues" do
    it "matches direct rendering across cancellation, retargeting, a bar jump and an overlap" do
      files do |streams|
        intro = Section.new("Intro", "a", 240.0, fade_beats: 0.5, curve: "linear")
        list = A::MusicPlaylist.new([intro, parts.last], true)
        game = A::Headless.new
        output = game.output
        mixer = A::Mixer.new
        source = A::PlaylistSource.new(list, streams, beats_per_bar: 2)
        mixer.play_source(source)
        cue = output.play_playlist(song(list), streams)
        streams.clear
        list.sections.clear
        output.playlist_status(cue).should be_nil
        compare = ->(frames : Int32) { game.render(frames).should eq(render(mixer, frames)) }
        compare.call(500)
        output.queue_section(cue, "Intro", "beat")
        output.cancel_jump(cue)
        compare.call(100)
        output.playlist_status(cue).as(A::PlaylistStatus).remaining.should eq(42000 - 600)
        output.queue_section(cue, "Intro")
        output.queue_section(cue, "Main", "bar")
        source.queue("Main", "bar")
        compare.call(200)
        before = output.playlist_status(cue).as(A::PlaylistStatus)
        before.queued.should eq("Main")
        before.remaining.should eq(24000 - 800)
        compare.call(23251)
        status = output.playlist_status(cue).as(A::PlaylistStatus)
        status.section.should eq("Main")
        status.bpm.should eq(240.0)
        status.position.should eq(51)
        status.queued.should be_nil
        status.outgoing.should eq("Intro")
        status.curve.should eq("linear")
        status.fade_frames.should eq(6000)
        status.fade_remaining.should eq(5949)
        before.section.should eq("Intro")
        compare.call(13001)
        game.engine.mixer.voice_count.should eq(1)
        game.events.should be_empty
        output.stop(cue)
        output.cancel_jump(cue)
        output.queue_section(cue, "Main")
        output.stop(cue)
        game.render(1).first.should eq(0_f32)
        output.playlist_status(cue).should be_nil
        game.events.should eq([A::CueFinished.new(cue, :stopped)])
      ensure
        game.try(&.close)
        mixer.try(&.close)
      end
    end

    it "starts by name, uses the authored bus, and releases the cue on natural completion" do
      files do |streams|
        mix = A::MixerConfig.new(buses: [A::BusConfig.new("score", gain: 0.5_f32)])
        game = A::Headless.new(A::Output.new(mixer_config: mix))
        output = game.output
        music = song(A::MusicPlaylist.new(parts), "score")
        cue = output.play_playlist(music, streams, start: "Main")
        game.render(1).first.should be_close(-0.25, 0.001)
        output.playlist_status(cue).as(A::PlaylistStatus).remaining.should eq(11999)
        game.render(11999)
        output.playlist_status(cue).should be_nil
        output.queue_section(cue, "Intro")
        game.render(1)
        game.events.should eq([A::CueFinished.new(cue, :finished)])
      ensure
        game.try(&.close)
      end
    end

    it "isolates failed starts and leaves valid jumps intact after an invalid request" do
      files do |streams|
        game = A::Headless.new
        output = game.output
        music = song(A::MusicPlaylist.new(parts))
        expect_raises(ArgumentError) { output.play_playlist(song(nil), streams) }
        expect_raises(ArgumentError) { output.play_playlist(music, streams, start: "gone") }
        bad = output.play_playlist(music, {"a" => streams["a"]})
        cue = output.play_playlist(music, streams)
        output.queue_section(cue, "Main")
        output.queue_section(cue, "gone")
        output.queue_section(cue, "Intro", "wrong")
        game.render(1)
        events = game.events
        events.size.should eq(3)
        failure = events.first.as(A::CueFinished)
        failure.cue.should eq(bad)
        failure.kind.failed?.should be_true
        events[1].as(A::OutputError).message.should contain("gone")
        events[2].as(A::OutputError).message.should contain("beat")
        output.playlist_status(bad).should be_nil
        output.playlist_status(cue).as(A::PlaylistStatus).queued.should eq("Main")
        game.engine.mixer.voice_count.should eq(1)
      ensure
        game.try(&.close)
      end
    end

    it "uses the output rate for section times and rejects measurements at a different rate" do
      files do |streams|
        game = A::Headless.new(A::Output.new(24000))
        output = game.output
        music = song(A::MusicPlaylist.new(parts))
        bad = output.play_playlist(music, streams)
        measured = streams.transform_values { |stream| A::MusicStream.measure(stream.path, output.sample_rate) }
        cue = output.play_playlist(music, measured)
        game.render(12001)
        status = output.playlist_status(cue).as(A::PlaylistStatus)
        status.section.should eq("Main")
        status.position.should eq(1)
        status.remaining.should eq(5999)
        failure = game.events.first.as(A::CueFinished)
        failure.cue.should eq(bad)
        failure.kind.failed?.should be_true
        failure.error.to_s.should contain("24000")
      ensure
        game.try(&.close)
      end
    end

    it "recovers after the mixer rejects a playlist at voice capacity" do
      files do |streams|
        game = A::Headless.new
        output = game.output
        clip = A::Sound.new(Slice(Float32).new(2, 0_f32))
        A::Mixer::DEFAULT_MAX_VOICES.times { output.play(clip) }
        music = song(A::MusicPlaylist.new(parts))
        rejected = output.play_playlist(music, streams)
        game.render(1)
        failures = game.events.select(A::CueFinished).select(&.kind.failed?)
        failures.map(&.cue).should eq([rejected])
        failures.first.error.to_s.should contain("capacity")
        output.playlist_status(rejected).should be_nil
        cue = output.play_playlist(music, streams)
        game.render(1).first.should be_close(0.25, 0.001)
        output.playlist_status(cue).as(A::PlaylistStatus).position.should eq(1)
      ensure
        game.try(&.close)
      end
    end

    it "publishes pending jumps and stops through the device thread even while suspended" do
      files do |streams|
        world = Garnet::World.new
        world.add_plugin(A::Plugin.new(device: true))
        world.resource(Garnet::Lifecycle).dispatch(:suspend)
        output = world.resource(A::Output)
        cue = output.play_playlist(song(A::MusicPlaylist.new(parts, true)), streams)
        output.queue_section(cue, "Main", "beat")
        deadline = Time.instant + 5.seconds
        until output.playlist_status(cue).try(&.queued) == "Main"
          fail "Queued jump did not reach the world" if Time.instant > deadline
          world.frame(0_f32)
          sleep 2.milliseconds
        end
        output.playlist_status(cue).as(A::PlaylistStatus).position.should eq(0)
        output.stop(cue)
        stopped = false
        until stopped
          fail "Playlist failed to stop" if Time.instant > deadline
          world.frame(0_f32)
          world.events(A::CueFinished) { |event| stopped = true if event.cue == cue && event.kind.stopped? }
          sleep 2.milliseconds
        end
        output.playlist_status(cue).should be_nil
      ensure
        world.try(&.close)
      end
    end

    it "publishes independent playheads through the world and clears them at shutdown" do
      files do |streams|
        world = Garnet::World.new
        world.add_plugin(A::Plugin.new(device: false))
        output = world.resource(A::Output)
        music = song(A::MusicPlaylist.new(parts, true))
        one = output.play_playlist(music, streams)
        two = output.play_playlist(music, streams, start: "Main")
        world.frame(0.01_f32)
        output.playlist_status(one).as(A::PlaylistStatus).section.should eq("Intro")
        output.playlist_status(two).as(A::PlaylistStatus).section.should eq("Main")
        output.stop(one)
        world.frame(0.01_f32)
        output.playlist_status(one).should be_nil
        output.playlist_status(two).as(A::PlaylistStatus).position.should eq(960)
        world.close
        output.playlist_status(two).should be_nil
      end
    end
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
