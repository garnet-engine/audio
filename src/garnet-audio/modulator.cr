module Garnet::Audio
  alias LfoWaveform = Kino::DSP::LfoWaveform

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

  # Low-frequency oscillator modulator delegating waveform synthesis to
  # `Kino::DSP::Lfo`, with support for free-running Hz or clock-synced phase.
  class LfoModulator < Modulator
    getter clock_id : ClockId?
    getter cycles_per_tick : Float64
    getter value : Float64

    @lfo : Kino::DSP::Lfo
    @phase_frames : UInt64 = 0_u64

    def initialize(waveform : LfoWaveform = LfoWaveform::Sine,
                   frequency : Number = 1.0,
                   amplitude : Number = 1.0,
                   offset : Number = 0.0,
                   starting_phase : Number = 0.0,
                   @clock_id : ClockId? = nil,
                   cycles_per_tick : Number = 1.0)
      @cycles_per_tick = cycles_per_tick.to_f64
      raise ArgumentError.new("LFO parameters must be finite") unless @cycles_per_tick.finite?
      @lfo = Kino::DSP::Lfo.new(
        waveform: waveform,
        frequency: frequency,
        amplitude: amplitude,
        offset: offset,
        starting_phase: starting_phase,
      )
      @value = @lfo.value
    end

    def waveform : LfoWaveform
      @lfo.waveform
    end

    def frequency : Float64
      @lfo.frequency
    end

    def amplitude : Float64
      @lfo.amplitude
    end

    def offset : Float64
      @lfo.offset
    end

    def starting_phase : Float64
      @lfo.starting_phase
    end

    def step_frame(frame_idx : Int32, frame_clock : UInt64, sample_rate : Int32,
                   clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      phase = current_phase(frame_idx, sample_rate, clocks)
      val = @lfo.evaluate(phase)
      @value = val
      @trace[frame_idx] = val
      @phase_frames += 1_u64 if @clock_id.nil?
    end

    def finish_block(finish : UInt64, sample_rate : Int32,
                     clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      return if @lfo.waveform.noise?
      phase = post_block_phase(sample_rate, clocks)
      @value = @lfo.evaluate(phase)
    end

    private def current_phase(frame_idx : Int32, sample_rate : Int32, clocks : Hash(ClockId, Clock)) : Float64
      if cid = @clock_id
        ticks = clocks[cid]?.try(&.trace_at(frame_idx)) || 0.0
        @lfo.starting_phase + ticks * @cycles_per_tick
      else
        @lfo.starting_phase + (@phase_frames.to_f64 * @lfo.frequency) / sample_rate.to_f64
      end
    end

    private def post_block_phase(sample_rate : Int32, clocks : Hash(ClockId, Clock)) : Float64
      if cid = @clock_id
        ticks = clocks[cid]?.try(&.ticks) || 0.0
        @lfo.starting_phase + ticks * @cycles_per_tick
      else
        @lfo.starting_phase + (@phase_frames.to_f64 * @lfo.frequency) / sample_rate.to_f64
      end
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
