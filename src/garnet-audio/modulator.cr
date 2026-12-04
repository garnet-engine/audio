module Garnet::Audio
  # Oscillator waveform shapes for `LfoModulator`.
  enum LfoWaveform
    Sine
    Triangle
    Saw
    Square
    Noise
  end

  # Handle to a modulator (`LfoModulator` or `TweenerModulator`) owned by a `Mixer`.
  record ModulatorHandle, mixer_id : UInt64, id : ModulatorId

  # Maps a modulator's output range onto a target parameter range with optional easing.
  struct ModulatorMapping
    getter input_min : Float64
    getter input_max : Float64
    getter output_min : Float64
    getter output_max : Float64
    getter easing : Easing

    def initialize(input_min : Number = -1.0, input_max : Number = 1.0,
                   output_min : Number = 0.0, output_max : Number = 1.0,
                   @easing : Easing = Easing.linear)
      @input_min = input_min.to_f64
      @input_max = input_max.to_f64
      @output_min = output_min.to_f64
      @output_max = output_max.to_f64
      validate_bounds
    end

    def map(value : Float64) : Float64
      progress = ((value - @input_min) / (@input_max - @input_min)).clamp(0.0, 1.0)
      eased = @easing.apply(progress)
      @output_min + (@output_max - @output_min) * eased
    end

    private def validate_bounds : Nil
      unless @input_min.finite? && @input_max.finite? && @output_min.finite? && @output_max.finite?
        raise ArgumentError.new("ModulatorMapping bounds must be finite")
      end
      raise ArgumentError.new("ModulatorMapping input_min and input_max cannot be equal") if @input_min == @input_max
    end
  end

  # Base class for real-time control-rate / sample-rate parameter modulators.
  abstract class Modulator
    @trace : Slice(Float64) = Slice(Float64).empty

    abstract def value : Float64

    abstract def step_frame(frame_idx : Int32, frame_clock : UInt64, sample_rate : Int32,
                            clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil

    abstract def finish_block(finish : UInt64, sample_rate : Int32,
                              clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil

    def prepare_trace(frames : Int32) : Nil
      if @trace.size < frames
        @trace = Slice(Float64).new(frames, 0.0)
      end
    end

    def trace_at(frame_idx : Int32) : Float64
      frame_idx < @trace.size ? @trace[frame_idx] : value
    end
  end

  # Configuration builder for constructing an `LfoModulator`.
  struct LfoBuilder
    getter waveform : LfoWaveform
    getter frequency : Float64
    getter amplitude : Float64
    getter offset : Float64
    getter starting_phase : Float64
    getter clock_id : ClockId?
    getter cycles_per_tick : Float64

    def initialize(@waveform : LfoWaveform = LfoWaveform::Sine,
                   frequency : Number = 1.0,
                   amplitude : Number = 1.0,
                   offset : Number = 0.0,
                   starting_phase : Number = 0.0,
                   clock : ClockHandle? = nil,
                   clock_id : ClockId? = nil,
                   cycles_per_tick : Number = 1.0)
      @frequency = frequency.to_f64
      @amplitude = amplitude.to_f64
      @offset = offset.to_f64
      @starting_phase = starting_phase.to_f64
      @clock_id = clock ? clock.id : clock_id
      @cycles_per_tick = cycles_per_tick.to_f64
    end

    def build : LfoModulator
      LfoModulator.new(
        waveform: @waveform,
        frequency: @frequency,
        amplitude: @amplitude,
        offset: @offset,
        starting_phase: @starting_phase,
        clock_id: @clock_id,
        cycles_per_tick: @cycles_per_tick,
      )
    end
  end

  # Low-frequency oscillator modulator supporting free-running Hz or clock-synced phase.
  class LfoModulator < Modulator
    getter waveform : LfoWaveform
    getter frequency : Float64
    getter amplitude : Float64
    getter offset : Float64
    getter starting_phase : Float64
    getter clock_id : ClockId?
    getter cycles_per_tick : Float64
    getter value : Float64

    @phase_frames : UInt64 = 0_u64
    @rng_state : UInt64 = 0x9E3779B97F4A7C15_u64

    def initialize(@waveform : LfoWaveform = LfoWaveform::Sine,
                   frequency : Number = 1.0,
                   amplitude : Number = 1.0,
                   offset : Number = 0.0,
                   starting_phase : Number = 0.0,
                   @clock_id : ClockId? = nil,
                   cycles_per_tick : Number = 1.0)
      @frequency = frequency.to_f64
      @amplitude = amplitude.to_f64
      @offset = offset.to_f64
      @starting_phase = starting_phase.to_f64
      @cycles_per_tick = cycles_per_tick.to_f64
      validate_params
      @value = evaluate(wrap_phase(@starting_phase))
    end

    def step_frame(frame_idx : Int32, frame_clock : UInt64, sample_rate : Int32,
                   clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      phase = current_phase(frame_idx, sample_rate, clocks)
      val = evaluate(phase)
      @value = val
      @trace[frame_idx] = val
      @phase_frames += 1_u64 if @clock_id.nil?
    end

    def finish_block(finish : UInt64, sample_rate : Int32,
                     clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      return if @waveform.noise?
      phase = post_block_phase(sample_rate, clocks)
      @value = evaluate(phase)
    end

    private def validate_params : Nil
      unless @frequency.finite? && @frequency >= 0.0
        raise ArgumentError.new("LFO frequency must be finite and >= 0")
      end
      unless @amplitude.finite? && @offset.finite? && @starting_phase.finite? && @cycles_per_tick.finite?
        raise ArgumentError.new("LFO parameters must be finite")
      end
    end

    private def current_phase(frame_idx : Int32, sample_rate : Int32, clocks : Hash(ClockId, Clock)) : Float64
      if cid = @clock_id
        ticks = clocks[cid]?.try(&.trace_at(frame_idx)) || 0.0
        wrap_phase(@starting_phase + ticks * @cycles_per_tick)
      else
        wrap_phase(@starting_phase + (@phase_frames.to_f64 * @frequency) / sample_rate.to_f64)
      end
    end

    private def post_block_phase(sample_rate : Int32, clocks : Hash(ClockId, Clock)) : Float64
      if cid = @clock_id
        ticks = clocks[cid]?.try(&.ticks) || 0.0
        wrap_phase(@starting_phase + ticks * @cycles_per_tick)
      else
        wrap_phase(@starting_phase + (@phase_frames.to_f64 * @frequency) / sample_rate.to_f64)
      end
    end

    private def evaluate(phase : Float64) : Float64
      raw = case @waveform
            in .sine?
              ::Math.sin(phase * 2.0 * ::Math::PI)
            in .triangle?
              shifted = wrap_phase(phase + 0.25)
              1.0 - 4.0 * (shifted - 0.5).abs
            in .saw?
              2.0 * phase - 1.0
            in .square?
              phase < 0.5 ? 1.0 : -1.0
            in .noise?
              next_noise
            end
      @offset + @amplitude * raw
    end

    private def wrap_phase(raw : Float64) : Float64
      raw - raw.floor
    end

    private def next_noise : Float64
      state = @rng_state
      state ^= state >> 12
      state ^= state << 25
      state ^= state >> 27
      @rng_state = state
      bits = (state &* 0x2545F4914F6CDD1D_u64) >> 11
      (bits.to_f64 / (1_u64 << 53).to_f64) * 2.0 - 1.0
    end
  end

  # Smoothly tweenable scalar modulator driven by `Mixer#set_modulator_value`.
  class TweenerModulator < Modulator
    @parameter : Parameter

    def initialize(initial_value : Number = 0.0)
      val = initial_value.to_f64
      raise ArgumentError.new("Tweener initial value must be finite") unless val.finite?
      @parameter = Parameter.new(val)
    end

    def value : Float64
      @parameter.value
    end

    def set(target : Float64, tween : Tween, current_frame : UInt64, sample_rate : Int32) : Nil
      raise ArgumentError.new("Tweener target value must be finite") unless target.finite?
      @parameter.tween_to(target, tween, current_frame, sample_rate)
    end

    def step_frame(frame_idx : Int32, frame_clock : UInt64, sample_rate : Int32,
                   clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      @trace[frame_idx] = @parameter.sample(frame_idx, frame_clock, clocks, modulators)
    end

    def finish_block(finish : UInt64, sample_rate : Int32,
                     clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      @parameter.settle(finish, modulators)
    end
  end
end
