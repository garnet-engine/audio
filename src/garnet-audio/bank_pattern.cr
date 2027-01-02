require "json"

module Garnet::Audio
  alias PatternPoint = Kino::Mixer::PatternPoint
  alias BankDynamics = Kino::Mixer::BankDynamics
  alias BankPattern = Kino::Mixer::BankPattern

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
