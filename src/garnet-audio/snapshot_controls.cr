module Garnet::Audio
  record SendTarget, bus : String, target : String
  record InsertTarget, bus : String, index : Int32, type : String, param : String

  # Controls are bound once while the rack is built. Buffer sizes, impulse
  # responses, filter modes and other structural settings stay on the insert.
  abstract class Effect
    private record Lane, parameter : Parameter, write : Proc(Float64, Nil)
    @lanes = {} of String => Lane
    @ramping = false
    getter control_type = ""

    # :nodoc:
    def bind_control(@control_type : String, name : String, initial : Float64, &write : Float64 -> Nil)
      @lanes[name] = Lane.new(Parameter.new(initial), write)
    end

    def control_value(name : String) : Float64
      @lanes[name].parameter.value
    end

    # :nodoc:
    def automate(target : InsertTarget, value : Float64, tween : Tween, clock, rate)
      raise ArgumentError.new("Insert type changed on #{target.bus}") unless target.type == @control_type
      lane = @lanes[target.param]? || raise ArgumentError.new("Unknown insert control #{target.param}")
      # A full snapshot usually changes just a few controls. Do not put
      # unchanged inserts through per-frame processing for the whole fade.
      return if lane.parameter.value == value && !lane.parameter.automated?
      lane.parameter.tween_to(value, tween, clock, rate)
      if lane.parameter.automated?
        @ramping = true
      else
        lane.write.call(value)
      end
    end

    # Preserve delay lines and detector history across automation. A static
    # rack takes the normal block path, including after the last ramp ends.
    def process_mix(buffer, rate, clock, clocks, modulators, rendered = 0)
      return process_segment(buffer, rate, rendered) unless @ramping
      frames = buffer.size // 2
      frames.times do |i|
        @lanes.each_value do |lane|
          next unless lane.parameter.automated?
          lane.write.call(lane.parameter.sample(i, clock + i.to_u64, clocks, modulators))
        end
        process_segment(buffer[i * 2, 2], rate, rendered + i)
      end
      @ramping = false
      @lanes.each_value do |lane|
        next unless lane.parameter.automated?
        lane.parameter.settle(clock + frames.to_u64, modulators)
        lane.write.call(lane.parameter.value)
        @ramping = true if lane.parameter.automated?
      end
    end
  end
end
