require "./sound_patch"

module Garnet::Audio
  # Each voice owns its phase, random stream, filters and control ramps.
  class PatchSource < SoundSource
    private class Unit
      getter left = 0.0
      getter right = 0.0
      getter node : PatchNode
      @phase = 0.0
      @filter_l = 0.0
      @filter_r = 0.0
      @input : Array(Unit?)
      @clip : Sound?
      @value = 0.0
      @target = 0.0
      @remaining = 0

      def initialize(@node : PatchNode, units : Array(Unit), clips : Hash(String, Sound))
        @input = @node.inputs.map { |index| index < 0 ? nil : units[index] }
        @value = @node.values.first? || 0.0
        if name = @node.clip
          @clip = clips[name]? || raise ArgumentError.new("Missing patch clip #{name}")
        end
      end

      def set(value : Float64, frames : Int32)
        unless @node.values[1] <= value <= @node.values[2] && frames >= 0
          raise ArgumentError.new("Invalid parameter #{@node.id} value or ramp")
        end
        @target = value
        @remaining = frames
        @value = value if frames.zero?
      end

      private def input(index, right = false) : Float64
        if source = @input[index]
          right ? source.right : source.left
        else
          @node.values[index]
        end
      end

      def step(time, rate, rng)
        op = @node.op
        case op
        when .parameter?
          if @remaining > 0
            @value += (@target - @value) / @remaining
            @remaining -= 1
          end
          @left = @right = @value
        when .sine?, .triangle?, .pulse?, .lfo?
          @left = @right = oscillator(op, rate)
        when .noise?
          @left = @right = rng.rand * 2.0 - 1.0
        when .envelope?
          @left = @right = envelope(time)
        when .clip?
          sample_clip(rate)
        else
          @left = process(op, false, rate)
          @right = process(op, true, rate)
        end
      end

      private def oscillator(op, rate)
        phase = @phase
        @phase += input(0).clamp(0.0, rate * 0.5) / rate
        @phase -= 1.0 if @phase >= 1.0
        case op
        when .triangle? then 1.0 - (phase - 0.5).abs * 4.0
        when .pulse?    then phase < input(1).clamp(0.01, 0.99) ? 1.0 : -1.0
        when .lfo?      then 1.0 - input(1).clamp(0.0, 1.0) * (0.5 + 0.5 * ::Math.cos(phase * 2 * ::Math::PI))
        else                 ::Math.sin(phase * 2 * ::Math::PI)
        end
      end

      private def envelope(time)
        attack = input(0).clamp(0.0, 10.0)
        return time / attack if time < attack
        decay = input(1).clamp(0.0, 10.0)
        return 0.0 if decay.zero?
        (1.0 - (time - attack) / decay).clamp(0.0, 1.0)
      end

      private def sample_clip(rate)
        clip = @clip || return
        looping = input(1) >= 0.5
        if @phase >= clip.frames
          unless looping
            @left = @right = 0.0
            return
          end
          @phase %= clip.frames
        end
        i = @phase.to_i
        j = i + 1
        j = looping ? 0 : i if j == clip.frames
        t = @phase - i
        pcm = clip.samples
        @left = pcm[i * 2].to_f64 * (1.0 - t) + pcm[j * 2].to_f64 * t
        @right = pcm[i * 2 + 1].to_f64 * (1.0 - t) + pcm[j * 2 + 1].to_f64 * t
        @phase += input(0).clamp(0.05, 4.0) * clip.sample_rate / rate
      end

      private def process(op, right, rate)
        a = input(0, right)
        b = input(1, right)
        case op
        when .add?      then (a + b).clamp(-1e9, 1e9)
        when .multiply? then (a * b).clamp(-1e9, 1e9)
        when .mix?      then a + (b - a) * input(2, right).clamp(0.0, 1.0)
        when .drive?    then ::Math.tanh(a * b.clamp(0.0, 32.0))
        when .pan?      then a * (1.0 + (right ? b : -b)).clamp(0.0, 1.0)
        when .output?   then (a * b.clamp(0.0, 1.0)).clamp(-1.0, 1.0)
        else
          alpha = 1.0 - ::Math.exp(-2.0 * ::Math::PI * b.clamp(1.0, rate * 0.5) / rate)
          previous = right ? @filter_r : @filter_l
          filtered = previous + alpha * (a - previous)
          if right
            @filter_r = filtered
          else
            @filter_l = filtered
          end
          op.high_pass? ? a - filtered : filtered
        end
      end
    end

    getter frame = 0_i64
    @finished = false

    def finished? : Bool
      @finished
    end

    getter patch : SoundPatch
    @units = [] of Unit
    @parameters = {} of String => Unit
    @rng : Random

    def initialize(@patch : SoundPatch, clips : Hash(String, Sound) = {} of String => Sound)
      @rng = Random.new(@patch.seed)
      @patch.nodes.each_with_index do |node, index|
        next if index > @patch.output && !node.op.parameter?
        unit = Unit.new(node, @units, clips)
        @parameters[node.id] = unit if node.op.parameter?
        @units << unit if index <= @patch.output
      end
    end

    def parameter(name : String, value : Number, frames : Int32 = 0) : Nil
      unit = @parameters[name]? || raise ArgumentError.new("Unknown patch parameter #{name}")
      unit.set(value.to_f64, frames)
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      Audio.check_rate(sample_rate)
      raise ArgumentError.new("Expected stereo samples") if output.size.odd?
      count = output.size // 2
      limit = (@patch.duration * sample_rate).round.to_i64
      if @patch.duration > 0
        count = {count, limit - @frame}.min.clamp(0, count).to_i
      end
      last = @units.last
      count.times do |i|
        time = @frame / sample_rate
        @units.each(&.step(time, sample_rate, @rng))
        output[i * 2] = last.left.to_f32
        output[i * 2 + 1] = last.right.to_f32
        @frame += 1
      end
      @finished = @patch.duration > 0 && @frame >= limit
      count
    end
  end
end
