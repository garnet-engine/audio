module Garnet::Audio
  # Rate at which a `Clock` advances, specified in ticks/second or BPM.
  struct ClockSpeed
    enum Kind
      TicksPerSecond
      BeatsPerMinute
    end

    getter kind : Kind
    getter value : Float64

    def initialize(@kind : Kind, @value : Float64)
      raise ArgumentError.new("ClockSpeed must be finite and >= 0") unless @value.finite? && @value >= 0.0
    end

    def self.ticks_per_second(tps : Number) : self
      new(Kind::TicksPerSecond, tps.to_f64)
    end

    def self.beats_per_minute(bpm : Number) : self
      new(Kind::BeatsPerMinute, bpm.to_f64)
    end

    def ticks_per_second : Float64
      case @kind
      in .ticks_per_second? then @value
      in .beats_per_minute? then @value / 60.0
      end
    end
  end

  # Handle to a musical/beat clock owned by a `Mixer`.
  record ClockHandle, mixer_id : UInt64, id : ClockId do
    def time(ticks : Number) : ClockTime
      ClockTime.new(id, ticks.to_f64)
    end
  end

  struct StartTime
    def self.clock(clock : ClockHandle, ticks : Number) : self
      clock(ClockTime.new(clock.id, ticks.to_f64))
    end
  end

  # Sample-accurate musical/beat clock ticked inside `Mixer#render`.
  class Clock
    getter id : ClockId
    getter ticks : Float64 = 0.0
    getter? ticking : Bool

    @speed : Parameter
    @segment_start_ticks : Float64 = 0.0
    @segment_frames : UInt64 = 0_u64
    @trace : Slice(Float64) = Slice(Float64).empty

    def initialize(@id : ClockId, speed : ClockSpeed, *, @ticking : Bool = true)
      @speed = Parameter.new(speed.ticks_per_second, min: 0.0)
    end

    def time : ClockTime
      ClockTime.new(@id, @ticks)
    end

    def ticks_per_second : Float64
      @speed.value
    end

    def start : Nil
      commit_segment
      @ticking = true
    end

    def pause : Nil
      commit_segment
      @ticking = false
    end

    def stop : Nil
      @ticking = false
      @ticks = 0.0
      @segment_start_ticks = 0.0
      @segment_frames = 0_u64
    end

    def set_speed(speed : ClockSpeed, tween : Tween, current_frame : UInt64, sample_rate : Int32) : Nil
      commit_segment
      @speed.tween_to(speed.ticks_per_second, tween, current_frame, sample_rate)
    end

    def prepare_trace(frames : Int32) : Nil
      if @trace.size < frames
        @trace = Slice(Float64).new(frames, 0.0)
      end
    end

    def record_trace(frame_idx : Int32) : Nil
      @trace[frame_idx] = @ticks
    end

    def trace_at(frame_idx : Int32) : Float64
      frame_idx < @trace.size ? @trace[frame_idx] : @ticks
    end

    def advance_one(frame_idx : Int32, frame_clock : UInt64, sample_rate : Int32,
                    clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      if @speed.automated?
        commit_segment
        tps = @speed.sample(frame_idx, frame_clock, clocks, modulators)
        if @ticking
          @ticks += tps / sample_rate.to_f64
          @segment_start_ticks = @ticks
        end
      elsif @ticking
        @segment_frames += 1_u64
        @ticks = @segment_start_ticks + (@segment_frames.to_f64 * @speed.value) / sample_rate.to_f64
      end
    end

    def settle(finish : UInt64, modulators : Hash(ModulatorId, Modulator)) : Nil
      @speed.settle(finish, modulators)
    end

    private def commit_segment : Nil
      @segment_start_ticks = @ticks
      @segment_frames = 0_u64
    end
  end
end
