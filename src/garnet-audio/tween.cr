require "./mix_curve"

module Garnet::Audio
  alias ClockId = UInt32
  alias ModulatorId = UInt32

  # Easing curves matching Kira's tween easing variants.
  struct Easing
    enum Kind
      Linear
      InPowf
      OutPowf
      InOutPowf
      InPowi
      OutPowi
      InOutPowi
      SmoothStep
    end

    getter kind : Kind
    getter power_f : Float64
    getter power_i : Int32

    def initialize(@kind : Kind = Kind::Linear, @power_f : Float64 = 1.0, @power_i : Int32 = 1, @mix_curve : MixCurve? = nil)
    end

    Linear     = new(Kind::Linear)
    SmoothStep = new(Kind::SmoothStep)

    def self.linear : self
      Linear
    end

    def self.smooth_step : self
      SmoothStep
    end

    def self.in_powf(power : Number) : self
      val = check_powf(power.to_f64)
      new(Kind::InPowf, power_f: val)
    end

    def self.out_powf(power : Number) : self
      val = check_powf(power.to_f64)
      new(Kind::OutPowf, power_f: val)
    end

    def self.in_out_powf(power : Number) : self
      val = check_powf(power.to_f64)
      new(Kind::InOutPowf, power_f: val)
    end

    def self.in_powi(power : Int32) : self
      val = check_powi(power)
      new(Kind::InPowi, power_i: val)
    end

    def self.out_powi(power : Int32) : self
      val = check_powi(power)
      new(Kind::OutPowi, power_i: val)
    end

    def self.in_out_powi(power : Int32) : self
      val = check_powi(power)
      new(Kind::InOutPowi, power_i: val)
    end

    def with_curve(curve : MixCurve) : self
      Easing.new(kind, power_f, power_i, curve)
    end

    def apply(progress : Float64) : Float64
      clamped = progress.clamp(0.0, 1.0)
      if curve = @mix_curve
        return curve.apply(clamped) if curve.influence == 1.0
        return curve.apply(clamped, base_progress(clamped))
      end
      base_progress(clamped)
    end

    private def base_progress(clamped : Float64) : Float64
      case @kind
      in .linear?      then clamped
      in .in_powf?     then clamped ** @power_f
      in .out_powf?    then 1.0 - (1.0 - clamped) ** @power_f
      in .in_out_powf? then apply_in_out_powf(clamped, @power_f)
      in .in_powi?     then clamped ** @power_i
      in .out_powi?    then 1.0 - (1.0 - clamped) ** @power_i
      in .in_out_powi? then apply_in_out_powi(clamped, @power_i)
      in .smooth_step? then clamped * clamped * (3.0 - 2.0 * clamped)
      end
    end

    private def apply_in_out_powf(clamped : Float64, power : Float64) : Float64
      if clamped < 0.5
        0.5 * (2.0 * clamped) ** power
      else
        1.0 - 0.5 * (2.0 * (1.0 - clamped)) ** power
      end
    end

    private def apply_in_out_powi(clamped : Float64, power : Int32) : Float64
      if clamped < 0.5
        0.5 * (2.0 * clamped) ** power
      else
        1.0 - 0.5 * (2.0 * (1.0 - clamped)) ** power
      end
    end

    private def self.check_powf(power : Float64) : Float64
      raise ArgumentError.new("Easing power must be finite and > 0") unless power.finite? && power > 0.0
      power
    end

    private def self.check_powi(power : Int32) : Int32
      raise ArgumentError.new("Easing integer power must be > 0") unless power > 0
      power
    end
  end

  # A point in musical/tick time on a specific mixer clock.
  record ClockTime, clock_id : ClockId, ticks : Float64 do
    def +(other : Number) : ClockTime
      ClockTime.new(clock_id, ticks + other.to_f64)
    end

    def -(other : Number) : ClockTime
      ClockTime.new(clock_id, ticks - other.to_f64)
    end
  end

  # Specifies when a voice starts playing or a parameter tween begins.
  struct StartTime
    enum Kind
      Immediate
      Delay
      Clock
    end

    getter kind : Kind
    getter delay_seconds : Float64
    getter clock_time : ClockTime?

    def initialize(@kind : Kind = Kind::Immediate, @delay_seconds : Float64 = 0.0, @clock_time : ClockTime? = nil)
    end

    Immediate = new(Kind::Immediate)

    def self.immediate : self
      Immediate
    end

    def self.delay(seconds : Number) : self
      secs = seconds.to_f64
      raise ArgumentError.new("StartTime delay must be finite and >= 0") unless secs.finite? && secs >= 0.0
      new(Kind::Delay, delay_seconds: secs)
    end

    def self.delay(span : Time::Span) : self
      raise ArgumentError.new("StartTime delay cannot be negative") if span < Time::Span.zero
      new(Kind::Delay, delay_seconds: span.total_seconds)
    end

    def self.clock(clock_time : ClockTime) : self
      raise ArgumentError.new("ClockTime ticks must be finite") unless clock_time.ticks.finite?
      new(Kind::Clock, clock_time: clock_time)
    end

    def self.clock(clock_id : ClockId, ticks : Number) : self
      clock(ClockTime.new(clock_id, ticks.to_f64))
    end

    def immediate? : Bool
      @kind.immediate?
    end

    def delay? : Bool
      @kind.delay?
    end

    def clock? : Bool
      @kind.clock?
    end
  end

  # Describes a smooth parameter transition with an optional start time and easing curve.
  struct Tween
    getter start_time : StartTime
    getter duration : Float64
    getter easing : Easing

    def initialize(@start_time : StartTime = StartTime.immediate,
                   duration : Number | Time::Span = 0.0,
                   @easing : Easing = Easing.linear)
      secs = duration.is_a?(Time::Span) ? duration.total_seconds : duration.to_f64
      raise ArgumentError.new("Tween duration must be finite and >= 0") unless secs.finite? && secs >= 0.0
      @duration = secs
    end

    Instant = new(StartTime.immediate, 0.0, Easing.linear)

    def self.instant : self
      Instant
    end

    def self.linear(duration : Number | Time::Span, start_time : StartTime = StartTime.immediate) : self
      new(start_time: start_time, duration: duration, easing: Easing.linear)
    end
  end

  # Sample-accurate parameter holder supporting instant sets, eased tweens
  # (including clock-synced triggers), equal-power frame ramps, and live
  # modulator bindings.
  class Parameter
    private struct ActiveTween
      property start_frame : UInt64
      property duration_frames : UInt64
      property start_value : Float64
      property target_value : Float64
      property easing : Easing
      property? equal_power : Bool

      def initialize(@start_frame : UInt64, @duration_frames : UInt64,
                     @start_value : Float64, @target_value : Float64,
                     @easing : Easing = Easing.linear, @equal_power : Bool = false)
      end

      def value_at(frame : UInt64) : Float64
        return @start_value if frame < @start_frame
        if @duration_frames == 0_u64 || frame >= @start_frame + @duration_frames
          return @target_value
        end
        progress = (frame - @start_frame).to_f64 / @duration_frames.to_f64
        if @equal_power
          # Interpolate power within a stem. Summing two correlated copies
          # would boost a shared, unchanged stem by 3 dB at the midpoint.
          return @start_value if @start_value == @target_value
          fade_in = ::Math.sin(progress * ::Math::PI * 0.5)
          a = @start_value * @start_value
          ::Math.sqrt((a + (@target_value * @target_value - a) * fade_in * fade_in).clamp(0.0, 1.0))
        else
          eased = @easing.apply(progress)
          @start_value + (@target_value - @start_value) * eased
        end
      end

      def finished?(frame : UInt64) : Bool
        frame >= @start_frame + @duration_frames
      end
    end

    private struct PendingClockTween
      getter clock_time : ClockTime
      getter duration_frames : UInt64
      getter target_value : Float64
      getter easing : Easing

      def initialize(@clock_time : ClockTime, @duration_frames : UInt64,
                     @target_value : Float64, @easing : Easing)
      end
    end

    private struct ModulatorBinding
      getter modulator_id : ModulatorId
      getter mapping : ModulatorMapping

      def initialize(@modulator_id : ModulatorId, @mapping : ModulatorMapping)
      end
    end

    getter value : Float64
    @active_tween : ActiveTween? = nil
    @next_ramp : ActiveTween? = nil
    @pending_clock : PendingClockTween? = nil
    @binding : ModulatorBinding? = nil
    @min : Float64?
    @max : Float64?

    def initialize(initial : Float64, *, @min : Float64? = nil, @max : Float64? = nil)
      @value = clamp_value(initial)
    end

    def automated? : Bool
      !@active_tween.nil? || !@pending_clock.nil? || !@binding.nil?
    end

    def bound? : Bool
      !@binding.nil?
    end

    def set(target : Float64) : Nil
      @value = clamp_value(target)
      @next_ramp = nil
      @active_tween = nil
      @pending_clock = nil
      @binding = nil
    end

    def bind(modulator_id : ModulatorId, mapping : ModulatorMapping) : Nil
      @active_tween = nil
      @pending_clock = nil
      @next_ramp = nil
      @binding = ModulatorBinding.new(modulator_id, mapping)
    end

    def unbind : Nil
      @binding = nil
    end

    def ramp_frames(target : Float64, start_frame : UInt64, duration_frames : UInt64,
                    current_frame : UInt64, *, equal_power : Bool = false) : Nil
      clamped = clamp_value(target)
      @binding = nil
      @pending_clock = nil
      # Replace queued changes, but let an audible fade run up to the
      # new boundary. This stays bounded even when gameplay retargets rapidly.
      @next_ramp = nil
      if (prior = @active_tween) && prior.start_frame < current_frame && start_frame > current_frame
        @next_ramp = ActiveTween.new(start_frame, duration_frames, prior.value_at(start_frame), clamped, Easing.linear, equal_power)
      elsif duration_frames == 0_u64 && start_frame <= current_frame
        @value = clamped
        @active_tween = nil
      else
        @active_tween = ActiveTween.new(start_frame, duration_frames, @value, clamped, Easing.linear, equal_power)
      end
    end

    private def advance_ramp(frame : UInt64) : Nil
      if (queued = @next_ramp) && frame >= queued.start_frame
        @active_tween = queued
        @next_ramp = nil
      end
    end

    def tween_to(target : Float64, tween : Tween, current_frame : UInt64, sample_rate : Int32) : Nil
      clamped = clamp_value(target)
      @binding = nil
      @pending_clock = nil
      @active_tween = nil
      @next_ramp = nil
      duration_frames = (tween.duration * sample_rate).round.to_u64

      case tween.start_time.kind
      in .immediate?
        schedule_from_frame(clamped, current_frame, duration_frames, current_frame, tween.easing)
      in .delay?
        delay_frames = (tween.start_time.delay_seconds * sample_rate).round.to_u64
        schedule_from_frame(clamped, current_frame + delay_frames, duration_frames, current_frame, tween.easing)
      in .clock?
        if clock_time = tween.start_time.clock_time
          @pending_clock = PendingClockTween.new(clock_time, duration_frames, clamped, tween.easing)
        end
      end
    end

    # Evaluates the parameter at *frame_idx* (relative to block start) and
    # *frame_clock* (absolute mixer sample frame), activating pending clock
    # tweens on the exact matching frame.
    def sample(frame_idx : Int32, frame_clock : UInt64,
               clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Float64
      if binding = @binding
        return sample_modulator(binding, frame_idx, modulators)
      end
      check_pending_clock(frame_idx, frame_clock, clocks)
      advance_ramp(frame_clock)
      if tween = @active_tween
        val = clamp_value(tween.value_at(frame_clock))
        @value = val
        @active_tween = nil if @next_ramp.nil? && tween.finished?(frame_clock)
        return val
      end
      @value
    end

    # Updates `@value` to reflect the end of a rendered block at *finish*.
    def settle(finish : UInt64, modulators : Hash(ModulatorId, Modulator)) : Nil
      if binding = @binding
        if mod = modulators[binding.modulator_id]?
          @value = clamp_value(binding.mapping.map(mod.value))
        end
        return
      end
      advance_ramp(finish)
      if tween = @active_tween
        @value = clamp_value(tween.value_at(finish))
        @active_tween = nil if @next_ramp.nil? && tween.finished?(finish)
      end
    end

    # Advances pending clock triggers across silent frames `0...count` when a
    # voice is delayed past the start of a render block.
    def advance_silent(count : Int32, start_clock : UInt64,
                       clocks : Hash(ClockId, Clock), modulators : Hash(ModulatorId, Modulator)) : Nil
      return unless automated?
      if @pending_clock
        count.times do |frame_idx|
          break unless @pending_clock
          check_pending_clock(frame_idx, start_clock + frame_idx.to_u64, clocks)
        end
      end
      settle(start_clock + count.to_u64, modulators)
    end

    private def schedule_from_frame(target : Float64, start_frame : UInt64, duration_frames : UInt64,
                                    current_frame : UInt64, easing : Easing) : Nil
      if duration_frames == 0_u64 && start_frame <= current_frame
        @value = target
      else
        @active_tween = ActiveTween.new(start_frame, duration_frames, @value, target, easing, false)
      end
    end

    private def sample_modulator(binding : ModulatorBinding, frame_idx : Int32,
                                 modulators : Hash(ModulatorId, Modulator)) : Float64
      if mod = modulators[binding.modulator_id]?
        val = clamp_value(binding.mapping.map(mod.trace_at(frame_idx)))
        @value = val
        return val
      end
      @value
    end

    private def check_pending_clock(frame_idx : Int32, frame_clock : UInt64,
                                    clocks : Hash(ClockId, Clock)) : Nil
      pending = @pending_clock
      return unless pending
      clock = clocks[pending.clock_time.clock_id]?
      return unless clock
      return if clock.trace_at(frame_idx) < pending.clock_time.ticks

      @pending_clock = nil
      if pending.duration_frames == 0_u64
        @value = pending.target_value
      else
        @active_tween = ActiveTween.new(
          frame_clock, pending.duration_frames, @value, pending.target_value, pending.easing, false
        )
      end
    end

    private def clamp_value(raw : Float64) : Float64
      val = raw
      if min = @min
        val = min if val < min
      end
      if max = @max
        val = max if val > max
      end
      val
    end
  end
end
