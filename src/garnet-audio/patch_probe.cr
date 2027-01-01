module Garnet::Audio
  # One bounded, chronological trace. No reference back to a voice or its
  # clips, so a stopped trace can remain visible in a debugger.
  class PatchProbe
    MAX_FRAMES = 65_536
    getter name : String
    getter? event : Bool
    getter capacity : Int32
    getter first_frame = 0_i64
    getter size = 0
    getter sample_rate = 0
    property? paused = false
    @start = 0
    @samples : Slice(Tuple(Float64, Float64))

    def initialize(@name, @event, @capacity)
      raise ArgumentError.new("Invalid patch probe capacity") unless (1..MAX_FRAMES).includes?(@capacity)
      @samples = Slice(Tuple(Float64, Float64)).new(@capacity, {0.0, 0.0})
    end

    # Resume with a fresh time axis if samples went by during a pause.
    def record(frame : Int64, rate : Int32, left : Float64, right : Float64) : Nil
      return if @paused
      if frame != @first_frame + @size || @sample_rate != rate
        @first_frame = frame
        @sample_rate = rate
        @size = @start = 0
      end
      @samples[(@start + @size) % @capacity] = {left, right}
      if @size == @capacity
        @start = (@start + 1) % @capacity
        @first_frame += 1
      else
        @size += 1
      end
    end

    def [](index : Int32)
      raise IndexError.new unless 0 <= index < @size
      @samples[(@start + index) % @capacity]
    end
  end
end
