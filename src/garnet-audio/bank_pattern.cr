require "json"

module Garnet::Audio
  record PatternPoint, interval : Float64, gain : Float32, pitch : Float32

  # One normalized gameplay value controls trigger spacing and the gain
  # and pitch multipliers of new voices. Interval at zero lives on BankPattern.
  record BankDynamics, interval : Float64, gain_from : Float64 = 1.0, gain_to : Float64 = 1.0,
    pitch_from : Float64 = 1.0, pitch_to : Float64 = 1.0, curve : String = "linear" do
    CURVES = {"linear" => Easing.linear, "smooth" => Easing.smooth_step,
              "ease_in" => Easing.in_powi(2), "ease_out" => Easing.out_powi(2)}

    def validate(minimum)
      raise ArgumentError.new("Invalid intensity interval") unless (minimum..10.0).includes?(interval)
      raise ArgumentError.new("Intensity gains must be 0..1") unless {gain_from, gain_to}.all? { |v| (0.0..1.0).includes?(v) }
      raise ArgumentError.new("Intensity pitch must be 0.1..4") unless {pitch_from, pitch_to}.all? { |v| (0.1..4.0).includes?(v) }
      raise ArgumentError.new("Unknown intensity curve") unless CURVES.has_key?(curve)
    end

    def at(base, intensity)
      t = CURVES[curve].apply(intensity)
      PatternPoint.new(base * (1 - t) + interval * t,
        (gain_from * (1 - t) + gain_to * t).to_f32, (pitch_from * (1 - t) + pitch_to * t).to_f32)
    end

    def to_json_any
      JSON.parse({interval: interval, gain_from: gain_from, gain_to: gain_to,
                  pitch_from: pitch_from, pitch_to: pitch_to, curve: curve}.to_json)
    end

    def self.from_json_any(node)
      obj = node.as_h
      target = obj["interval"]? || raise ArgumentError.new("Missing intensity interval")
      new(number(target), number(obj["gain_from"]?), number(obj["gain_to"]?),
        number(obj["pitch_from"]?), number(obj["pitch_to"]?), obj["curve"]?.try(&.as_s) || "linear")
    end

    private def self.number(value)
      value ? (value.as_f? || value.as_i64.to_f64) : 1.0
    end
  end

  # Optional automatic playback settings for one group. Count includes the
  # first attempt and suppressed triggers. Zero repeats until stopped.
  record BankPattern, count : Int32 = 8, interval : Float64 = 0.4,
    jitter : Float64 = 0.0, after_clip : Bool = false, seed : Int64? = nil,
    delay : Float64 = 0.0, dynamics : BankDynamics? = nil do
    def self.check_intensity(value)
      raise ArgumentError.new("Pattern intensity must be 0..1") unless (0.0..1.0).includes?(value)
    end

    def at(intensity : Float64) : PatternPoint
      BankPattern.check_intensity(intensity)
      dynamics.try(&.at(interval, intensity)) || PatternPoint.new(interval, 1_f32, 1_f32)
    end

    def validate : Nil
      raise ArgumentError.new("Pattern count must be 0..128") unless (0..128).includes?(count)
      raise ArgumentError.new("Pattern delay must be 0..10 seconds") unless (0.0..10.0).includes?(delay)
      minimum = after_clip ? 0.0 : 0.05
      dynamics.try(&.validate(minimum))
      raise ArgumentError.new("Pattern interval must be #{minimum}..10 seconds") unless (minimum..10.0).includes?(interval)
      raise ArgumentError.new("Pattern jitter must be 0..0.9") unless (0.0..0.9).includes?(jitter)
    end

    def to_json_any : JSON::Any
      data = JSON.parse({count: count, interval: interval, jitter: jitter, after_clip: after_clip, delay: delay}.to_json)
      dynamics.try { |value| data.as_h["dynamics"] = value.to_json_any }
      data.as_h["seed"] = JSON::Any.new(seed) if seed
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h
      pattern = new(obj["count"]?.try(&.as_i) || 8, seconds(obj["interval"]?, 0.4),
        seconds(obj["jitter"]?, 0.0), obj["after_clip"]?.try(&.as_bool) || false,
        obj["seed"]?.try(&.as_i64), seconds(obj["delay"]?, 0.0), obj["dynamics"]?.try { |raw| BankDynamics.from_json_any(raw) })
      pattern.validate
      pattern
    rescue TypeCastError | OverflowError
      raise ArgumentError.new("Invalid sound pattern fields")
    end

    private def self.seconds(value, default)
      value ? (value.as_f? || value.as_i64.to_f64) : default
    end
  end

  record BankAttempt, frame : UInt64, group : String, result : BankPlayResult?, skipped : String?

  # One independently stoppable run. Its voices share the player's group
  # limits and cooldown with manual triggers and other runs.
  class BankPlayback
    getter group : String
    getter pattern : BankPattern
    getter next_frame : UInt64
    getter attempts = 0_u64
    getter skipped = 0_u64
    getter error : String?
    getter? repeating = true
    getter parameters : Hash(String, String)
    @voices = [] of Voice
    @timing : Random
    @selection : Random
    getter intensity : Float64
    getter point : PatternPoint
    @gap_start = 0_u64
    @gap_frames = 0_u64
    @remaining = 1.0
    @variation = 1.0
    @backoff = false

    # :nodoc:
    def initialize(@player : SfxBankPlayer, @mixer : Mixer,
                   @group : String, @pattern : BankPattern, @parameters : Hash(String, String),
                   @observer : Proc(BankAttempt, Nil)?, @intensity : Float64 = 0.0)
      @point = @pattern.at(@intensity)
      @next_frame = @mixer.sample_clock + (@pattern.delay * @mixer.sample_rate).round.to_u64
      seed = @pattern.seed
      @timing = seed ? Random.new(seed) : Random.new
      @selection = seed ? Random.new(seed) : Random.new
    end

    # Change the pending interval in place, retaining its phase and jitter.
    # A start delay and an already sounding clip keep their original lengths.
    def intensity=(value : Float64)
      target = @pattern.at(value)
      @mixer.retime_pattern(self) do
        @intensity = value
        previous = @point
        @point = target
        now = @mixer.sample_clock
        if repeating? && @attempts > 0 && now < @next_frame && target.interval != previous.interval
          if now > @gap_start && @gap_frames > 0
            @remaining = (@remaining - (now - @gap_start) / @gap_frames).clamp(0.0, 1.0)
            @gap_start = now
          end
          @gap_frames = gap_frames
          @next_frame = @gap_start + (@gap_frames * @remaining).round.to_u64
        end
      end
    end

    def playing? : Bool
      repeating? || @voices.any? { |voice| @mixer.active?(voice) }
    end

    # Stop future triggers and optionally let existing sounds ring out.
    def stop(*, tails : Bool = false) : Nil
      @mixer.cancel_pattern(self)
      @repeating = false
      return if tails
      @voices.each { |voice| @mixer.stop(voice, notify: false) if @mixer.active?(voice) }
      @voices.clear
    end

    # :nodoc:
    def tick : Nil
      @voices.select! { |voice| @mixer.active?(voice) }
      result = begin
        @player.attempt(@group, @parameters, @point.gain, 0_f32, @selection, notify: false, pitch_scale: @point.pitch)
      rescue ex : Error
        @attempts &+= 1
        stream_failed(ex.message || "Could not open bank stream")
        @observer.try(&.call(BankAttempt.new(@mixer.sample_clock, @group, nil, @error)))
        return
      end
      if result
        @mixer.own_pattern_stream(result.voice, self)
        @voices << result.voice
      end
      @attempts &+= 1
      @skipped &+= 1 unless result
      @repeating = @pattern.count.zero? || @attempts < @pattern.count
      schedule_next(result) if @repeating
      @observer.try(&.call(BankAttempt.new(@mixer.sample_clock, @group, result, @player.last_skip)))
    end

    # :nodoc:
    def stream_failed(message : String) : Nil
      @error ||= message
      stop(tails: true)
    end

    private def schedule_next(result)
      @variation = 1.0 + @pattern.jitter * (@timing.rand * 2.0 - 1.0)
      @gap_start = @mixer.sample_clock
      @remaining = 1.0
      @backoff = result.nil?
      if @pattern.after_clip && result
        @gap_start += @player.duration_frames(result)
      end
      @gap_frames = gap_frames
      @next_frame = @gap_start + @gap_frames
    end

    private def gap_frames
      frames = (@point.interval * @variation * @mixer.sample_rate).round.to_u64
      # A skipped gapless trigger has no clip to advance the clock.
      @backoff && frames.zero? ? (@mixer.sample_rate * 0.005).round.to_u64 : frames
    end
  end
end
