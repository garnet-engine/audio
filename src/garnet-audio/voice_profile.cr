module Garnet::Audio
  # Values only. The worker never sees an Entity or the recorder.
  record VoiceReading, voice : Voice, cue : Cue?, state : Profile::AudioVoiceState,
    kind : Profile::AudioVoiceKind, bus : Int32, gain : Float32, pan : Float32

  struct CueFinished
    # Include the identity even for voices shorter than a single game frame.
    property profile_voice : Voice?

    # Profiling metadata must not change the observable event identity.
    def_equals_and_hash cue, kind, error
  end

  class Mixer
    # :nodoc:
    def capture_voices(into : Array(VoiceReading), cues : Hash(Voice, Cue)) : Nil
      check_owner
      into.clear
      @voices.each do |voice, state|
        kind = case state
               in Playback       then Profile::AudioVoiceKind::Clip
               in Streaming      then Profile::AudioVoiceKind::Stream
               in SourcePlayback then Profile::AudioVoiceKind::Source
               end
        status = if state.pending_clock || state.start > @sample_clock
                   Profile::AudioVoiceState::Scheduled
                 elsif state.is_a?(Playback) && state.virtual?
                   Profile::AudioVoiceState::Virtual
                 else
                   Profile::AudioVoiceState::Playing
                 end
        into << VoiceReading.new(voice, cues[voice]?, status, kind, state.bus, state.gain_param.value.to_f32, state.pan_param.value.to_f32)
      end
    end
  end

  class Engine
    # :nodoc:
    def capture_voices(into : Array(VoiceReading)) : Nil
      @mixer.capture_voices(into, @cues)
    end
  end

  class Output
    private record Owner, handle : EntityHandle, name : String?
    @origins = {} of Cue => Owner
    @emitters = {} of Cue => Owner

    # Attach the original entity when issuing a cue. A moving component
    # may override the association for just this frame with transient: true.
    def profile_emitter(cue : Cue, entity : Entity, *, transient : Bool = false) : Nil
      owners = transient ? @emitters : @origins
      owners[cue] = Owner.new(entity.handle, entity.name?)
    end

    # :nodoc:
    def reset_profile_owners : Nil
      @origins.clear
      @emitters.clear
    end

    # :nodoc:
    def record_voices(recorder : Profile::Recorder?, readings : Array(VoiceReading), events) : Nil
      if recorder && !recorder.closed?
        readings.each do |row|
          cue = row.cue
          owner = cue && (@emitters[cue]? || @origins[cue]?)
          recorder.audio_voice(row.state, cue: cue.try(&.id), mixer: row.voice.mixer_id, voice: row.voice.serial,
            kind: row.kind, bus: row.bus, gain: row.gain, pan: row.pan, entity: owner.try(&.handle), name: owner.try(&.name))
        end
      end
      events.each do |event|
        next unless event.is_a?(CueFinished)
        origin = @origins.delete(event.cue)
        next if !recorder || recorder.closed?
        owner = @emitters[event.cue]? || origin
        voice = event.profile_voice
        state = case event.kind
                in .finished? then Profile::AudioVoiceState::Finished
                in .skipped?  then Profile::AudioVoiceState::Skipped
                in .stopped?  then Profile::AudioVoiceState::Stopped
                in .failed?   then Profile::AudioVoiceState::Failed
                end
        recorder.audio_voice(state, cue: event.cue.id, mixer: voice.try(&.mixer_id), voice: voice.try(&.serial),
          entity: owner.try(&.handle), name: owner.try(&.name))
      end
      @emitters.clear
    end
  end
end
