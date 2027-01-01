module Garnet::Audio
  class Mixer
    # Priority is resolved once per render segment. A slot is claimed only
    # for frames the clip actually plays, so delayed starts, silent gain
    # ramps and natural completions can release capacity inside the buffer.
    private class ClipBudget
      private record Candidate, voice : Voice, clip : Playback, offset : Int32, priority : Int32, gain : Float64

      getter limit : Int32
      @ranked = [] of Candidate
      @used = Slice(Int32).empty
      @full_frames = 0

      def initialize(@limit : Int32)
        raise ArgumentError.new("Real clip limit must be positive") unless @limit > 0
      end

      # Walk from the master towards sources. Keep pre-fader paths audible
      # and allow automation to open a currently silent route mid-buffer.
      private def weight(group, buses)
        downstream = group.parent < 0 ? 1_f32 : buses[group.parent].clip_weight
        fader = group.gain_param.automated? ? 1_f32 : group.gain
        level = group.parent < 0 || group.routes_to?(buses[group.parent]) ? downstream * fader : 0_f32
        group.sends.each do |route|
          next unless group.routes_to?(buses[route.target])
          send_gain = route.gain_param.automated? ? 1_f32 : route.gain
          send_gain *= fader unless route.pre_fader?
          level = {level, send_gain * buses[route.target].clip_weight}.max
        end
        level
      end

      def prepare(frames, order, buses)
        order.reverse_each { |idx| buses[idx].clip_weight = weight(buses[idx], buses) }
        @used = Slice(Int32).new(frames) if @used.size < frames
        @used[0, frames].fill(0)
        @full_frames = 0
      end

      def add(voice, clip, offset, group)
        @ranked << Candidate.new(voice, clip, offset, clip.priority || group.clip_priority, clip.gain_param.value * group.clip_weight)
      end

      def each(&)
        @ranked.sort! do |a, b|
          order = b.priority <=> a.priority
          order = b.gain <=> a.gain if order == 0
          order == 0 ? a.voice.serial <=> b.voice.serial : order
        end
        @ranked.each { |entry| yield entry.voice, entry.clip, entry.offset }
      ensure
        @ranked.clear
      end

      def full?(frames) : Bool
        @full_frames == frames
      end

      def claim(index, gain) : Bool
        return false if gain.zero? || @used[index] >= @limit
        @used[index] += 1
        @full_frames += 1 if @used[index] == @limit
        true
      end
    end

    @clip_budget : ClipBudget?

    # Applies at the next render, including to already running clips
    # without an explicit priority override.
    def clip_priority(bus : Bus, priority : Int32) : Nil
      check_owner
      check_bus(bus)
      @buses[bus.index].clip_priority = priority
    end

    def max_real_clips : Int32?
      @clip_budget.try(&.limit)
    end

    def max_real_clips=(limit : Int32?) : Nil
      check_owner
      @clip_budget = limit.try { |value| ClipBudget.new(value) }
      @voices.each_value { |state| state.virtual = false if state.is_a?(Playback) } unless limit
    end

    # At the last rendered sample. Delayed clips have no slot until they start.
    def virtual?(voice : Voice) : Bool
      state = playback(voice)
      state.is_a?(Playback) && state.virtual?
    end

    def virtual_voice_count : Int32
      check_owner
      @voices.count { |_, state| state.is_a?(Playback) && state.virtual? }
    end

    # Fast-forward a whole inaudible block without touching PCM. Only use
    # integral phase increments so fractional pitch has identical rounding
    # to normal playback. Automated pitch stays on the sample path.
    private def skip_clip?(state, budget, frames, routed)
      return false if state.pitch_param.automated?
      muted = !state.gain_param.automated? && state.gain_param.value.zero?
      return false if routed && !budget.full?(frames) && !muted
      step = state.pitch_param.value * state.sound.sample_rate
      step == step.floor && state.phase == state.phase.floor
    end

    private def skip_clip(state, offset, frames) : Int32?
      state.virtual = true
      step = state.pitch_param.value * state.sound.sample_rate
      end_phase = state.limit.to_f64 * @sample_rate
      phase = state.phase + step * (frames - offset)
      if phase >= end_phase
        unless region = state.loop_frames
          return offset + ((end_phase - state.phase) / step).ceil.to_i
        end
        first = region[0].to_f64 * @sample_rate
        phase = first + (phase - first) % (end_phase - first)
      end
      state.phase = phase
      advance_voice_params_silent(state, frames)
      nil
    end
  end
end
