require "json"

module Garnet::Audio
  # Optional automatic playback settings for one group. Count includes the
  # first attempt and suppressed triggers. Zero repeats until stopped.
  record BankPattern, count : Int32 = 8, interval : Float64 = 0.4,
    jitter : Float64 = 0.0, after_clip : Bool = false, seed : Int64? = nil,
    delay : Float64 = 0.0 do
    def validate : Nil
      raise ArgumentError.new("Pattern count must be 0..128") unless (0..128).includes?(count)
      raise ArgumentError.new("Pattern delay must be 0..10 seconds") unless (0.0..10.0).includes?(delay)
      minimum = after_clip ? 0.0 : 0.05
      raise ArgumentError.new("Pattern interval must be #{minimum}..10 seconds") unless (minimum..10.0).includes?(interval)
      raise ArgumentError.new("Pattern jitter must be 0..0.9") unless (0.0..0.9).includes?(jitter)
    end

    def to_json_any : JSON::Any
      data = JSON.parse({count: count, interval: interval, jitter: jitter, after_clip: after_clip, delay: delay}.to_json)
      data.as_h["seed"] = JSON::Any.new(seed) if seed
      data
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h
      pattern = new(obj["count"]?.try(&.as_i) || 8, seconds(obj["interval"]?, 0.4),
        seconds(obj["jitter"]?, 0.0), obj["after_clip"]?.try(&.as_bool) || false,
        obj["seed"]?.try(&.as_i64), seconds(obj["delay"]?, 0.0))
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
    getter? repeating = true
    getter parameters : Hash(String, String)
    @voices = [] of Voice
    @timing : Random
    @selection : Random

    # :nodoc:
    def initialize(@player : SfxBankPlayer, @mixer : Mixer, @sounds : Hash(String, Sound),
                   @group : String, @pattern : BankPattern, @parameters : Hash(String, String),
                   @observer : Proc(BankAttempt, Nil)?)
      @next_frame = @mixer.sample_clock + (@pattern.delay * @mixer.sample_rate).round.to_u64
      seed = @pattern.seed
      @timing = seed ? Random.new(seed) : Random.new
      @selection = seed ? Random.new(seed) : Random.new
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
      result = @player.attempt(@group, @parameters, 1_f32, 0_f32, @selection, notify: false)
      @voices << result.voice if result
      @attempts &+= 1
      @skipped &+= 1 unless result
      @repeating = @pattern.count.zero? || @attempts < @pattern.count
      @next_frame = @mixer.sample_clock + spacing(result) if @repeating
      @observer.try(&.call(BankAttempt.new(@mixer.sample_clock, @group, result, @player.last_skip)))
    end

    private def spacing(result)
      seconds = @pattern.interval * (1.0 + @pattern.jitter * (@timing.rand * 2.0 - 1.0))
      frames = (seconds * @mixer.sample_rate).round.to_u64
      if @pattern.after_clip && result
        clip = @sounds[result.sound_id]
        frames += (clip.frames.to_f64 * @mixer.sample_rate / (clip.sample_rate.to_f64 * result.pitch)).ceil.to_u64
      elsif frames.zero?
        # A skipped gapless trigger has no duration. Back off while a
        # cooldown or a full mixer prevents it from playing.
        frames = (@mixer.sample_rate * 0.005).round.to_u64
      end
      frames
    end
  end
end
