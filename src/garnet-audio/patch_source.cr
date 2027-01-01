require "./sound_patch"
require "./patch_stream"
require "./patch_preset"
require "./patch_probe"

module Garnet::Audio
  # Each voice owns its phase, random stream, filters and control ramps.
  class PatchSource < SoundSource
    # Bind each wire once. Every consumer sees the same frame stamp, even
    # if the producer fires on adjacent samples or has several event ports.
    private class Pulse
      getter count = 0_i64
      getter last_frame : Int64?

      def snapshot
        {count: @count, last_frame: @last_frame}
      end

      def fire(frame)
        @last_frame = frame
        @count += 1
      end
    end

    # Shared with the inspector. Fraction runs from 0 to 1 within one stage.
    def self.adsr_level(start : Float64, target : Float64, fraction : Float64, curve : Float64)
      amount = curve == 1.0 ? fraction : fraction ** curve
      start + (target - start) * amount
    end

    private class Adsr
      private enum Stage
        Idle
        Attack
        Decay
        Sustain
        Release
      end

      @peak : Pulse
      @sustained : Pulse
      @finished : Pulse
      @stage = Stage::Idle
      @start = 0_i64
      @length = 0_i64
      @from = 0.0
      @target = 0.0
      @curve = 1.0

      def initialize(id, events)
        @peak = events["#{id}.peak"] = Pulse.new
        @sustained = events["#{id}.sustained"] = Pulse.new
        @finished = events["#{id}.finished"] = Pulse.new
      end

      private def level(frame)
        elapsed = frame - @start
        return @target if elapsed >= @length
        PatchSource.adsr_level(@from, @target, elapsed / @length, @curve)
      end

      private def ramp(stage, frame, rate, seconds, target, curve)
        @from = level(frame)
        @stage = stage
        @start = frame
        @length = (seconds.clamp(0.0, 10.0) * rate).round.to_i64
        @target = target
        @curve = curve.clamp(0.1, 8.0)
      end

      # Read each control only at the stage transition. Handle new hits
      # before deadlines so a retrigger cancels even a just-due finish.
      def step(frame, rate, hit, lift, &)
        if lift
          unless @stage.idle? || @stage.release?
            ramp(Stage::Release, frame, rate, yield(3), 0.0, yield(8))
          end
        elsif hit
          ramp(Stage::Attack, frame, rate, yield(0), 1.0, yield(6))
        end

        # Both attack and decay may finish on this very sample.
        if @stage.attack? && frame >= @start + @length
          @peak.fire(frame)
          ramp(Stage::Decay, frame, rate, yield(1), yield(2).clamp(0.0, 1.0), yield(7))
        end
        if @stage.decay? && frame >= @start + @length
          @sustained.fire(frame)
          @stage = Stage::Sustain
        elsif @stage.release? && frame >= @start + @length
          @finished.fire(frame)
          @stage = Stage::Idle
        end
        level(frame)
      end
    end

    # Port and shuffle storage is allocated once per router per voice.
    private class Routing
      @pulses : Array(Pulse)
      @random : Random?
      @order = Array(Int32).new(PATCH_ROUTE_STEPS.size) { |i| i }
      @length = 0
      @cursor = 0
      @previous = -1

      def initialize(node, events, seed : Int64)
        @pulses = node.op.route_ports.map { |port| events["#{node.id}.#{port}"] = Pulse.new }
        if node.op.trigger_shuffle?
          # Keep each instance independent of noise, graph order and sibling hits.
          stream = seed.to_u64!
          node.id.each_byte { |byte| stream = stream &* 257_u64 &+ byte }
          @random = Random.new(stream)
        end
      end

      def switch(frame, high)
        @pulses[high ? 0 : 1].fire(frame)
        high ? 1.0 : 0.0
      end

      def reset
        @length = @cursor = 0
        @previous = -1
      end

      def advance(frame, steps)
        length = steps.clamp(1.0, @order.size.to_f64).round.to_i
        if length != @length || @cursor == @length
          @cursor = 0
          @length = length
          @random.try { |random| shuffle(random) }
        end
        @previous = @order[@cursor]
        @pulses[@previous].fire(frame)
        @cursor += 1
        @pulses.last.fire(frame) if @cursor == @length
        (@previous + 1).to_f64
      end

      private def shuffle(random)
        @length.times { |i| @order[i] = i }
        (@length - 1).downto(1) { |i| @order.swap(i, random.rand(i + 1)) }
        # A fresh bag can start with the previous bag's final choice.
        if @length > 1 && @order[0] == @previous
          @order.swap(0, 1 + random.rand(@length - 1))
        end
      end
    end

    private class Unit
      getter left = 0.0
      getter right = 0.0
      getter node : PatchNode
      @phase = 0.0
      @filter_l = 0.0
      @filter_r = 0.0
      @input : Array(Unit?)
      @clip : Sound?
      @region : PatchClipRange?
      @looping = false
      getter stream : ClipStream?
      @value = 0.0
      @target = 0.0
      @remaining = 0
      @started : Int64? = nil
      @due : Float64? = nil
      @hits : Array(Int64)?
      @event_inputs : Array(Pulse?)
      @pulse : Pulse?
      @finished : Pulse?
      @looped : Pulse?
      @stopped : Pulse?
      @adsr : Adsr?
      @routing : Routing?
      @playing = false

      def initialize(@node : PatchNode, units : Array(Unit), clips, streams, events, seed)
        @input = @node.inputs.map { |index| index < 0 ? nil : units[index] }
        @event_inputs = @input.map_with_index do |source, index|
          next unless source
          port = @node.source_port(index)
          id = source.node.id
          events[port == "out" ? id : "#{id}.#{port}"]?
        end
        @value = @node.values.first? || 0.0
        @hits = Array(Int64).new(MAX_HITS) if @node.live_trigger?
        @pulse = events[@node.id] = Pulse.new if @node.op.event?
        @adsr = Adsr.new(@node.id, events) if @node.op.adsr?
        @routing = Routing.new(@node, events, seed) if @node.op.routing?
        if name = @node.clip
          @finished = events["#{@node.id}.finished"] = Pulse.new
          @looped = events["#{@node.id}.looped"] = Pulse.new
          @stopped = events["#{@node.id}.stopped"] = Pulse.new
          @playing = @input[2].nil?
          @looping = @node.values[1] >= 0.5
          if clip = @clip = clips[name]?
            @region = PatchClipRange.new(@node, clip.sample_rate)
          else
            file = streams[name]? || raise ArgumentError.new("Missing patch clip #{name}")
            @stream = ClipStream.new(file.path, @node)
          end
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

      # Descending order keeps playback to a peek and a pop. Only the
      # command path inserts, with storage reserved at voice creation.
      def schedule(frame : Int64)
        hits = @hits || raise ArgumentError.new("Not a trigger input")
        index = hits.index { |deadline| deadline <= frame } || hits.size
        return if hits[index]? == frame
        raise ArgumentError.new("Too many pending triggers for #{@node.id}") if hits.size >= MAX_HITS
        hits.insert(index, frame)
      end

      private def event(index, frame)
        @event_inputs[index].try(&.last_frame) == frame
      end

      def finish?(frame)
        event(2, frame)
      end

      private def external_hit(frame)
        return event(0, frame) if @input[0]
        hits = @hits || return false
        if hits.last? == frame
          hits.pop
          true
        else
          frame.zero? && @node.values[0] >= 0.5
        end
      end

      private def timed_hit(frame, rate, repeat)
        start = event(0, frame) || (repeat && frame.zero? && !@input[0])
        if event(1, frame)
          @due = nil
        elsif start
          @due = repeat ? frame.to_f64 : frame + input(2).clamp(0.0, 60.0) * rate
        end
        due = @due || return false
        return false if due.round > frame
        # Keep the unrounded deadline so fractional beats do not drift.
        @due = repeat ? due + input(2).clamp(0.001, 60.0) * rate : nil
        true
      end

      private def fire(op, frame, rate)
        hit = case op
              when .trigger?       then external_hit(frame)
              when .trigger_merge? then event(0, frame) || event(1, frame)
              else                      timed_hit(frame, rate, op.trigger_repeat?)
              end
        @pulse.try(&.fire(frame)) if hit
      end

      def step(frame, rate, rng)
        op = @node.op
        if route = @routing
          step_route(route, op, frame)
          return
        end
        case op
        when .event?
          fire(op, frame, rate)
        when .parameter?
          step_parameter
        when .sine?, .triangle?, .pulse?, .lfo?
          @left = @right = oscillator(op, rate)
        when .noise?
          @left = @right = rng.rand * 2.0 - 1.0
        when .envelope?
          step_envelope(frame, rate)
        when .adsr?
          step_adsr(frame, rate)
        when .clip?
          sample_clip(frame, rate)
        else
          step_stereo(op, frame, rate)
        end
      end

      private def step_envelope(frame, rate)
        @started = frame if event(2, frame)
        return if @input[2] && !@started
        @left = @right = envelope((frame - (@started || 0_i64)) / rate)
      end

      private def step_route(route, op, frame)
        if op.threshold?
          open = @left == 1.0
          boundary = open ? input(1) - input(2).clamp(0.0, 20000.0) : input(1)
          high = input(0) >= boundary
          @left = @right = route.switch(frame, high) if high != open
        elsif op.trigger_branch?
          @left = @right = route.switch(frame, input(1) >= 0.5) if event(0, frame)
        else
          if event(1, frame)
            route.reset
            @left = @right = 0.0
          end
          @left = @right = route.advance(frame, input(2)) if event(0, frame)
        end
      end

      private def step_stereo(op, frame, rate)
        case op
        when .sample_hold?
          if frame.zero? || event(1, frame)
            @left = input(0)
            @right = input(0, true)
          end
        when .smooth?
          @left = smooth(@left, false, frame, rate)
          @right = smooth(@right, true, frame, rate)
        when .map_range?, .quantize?, .note_to_frequency?, .semitones_to_ratio?, .db_to_gain?
          @left = convert(op, false)
          @right = convert(op, true)
        else
          @left = process(op, false, rate)
          @right = process(op, true, rate)
        end
      end

      private def smooth(previous, right, frame, rate)
        target = input(0, right)
        return target if frame.zero? || target == previous
        seconds = input(target > previous ? 1 : 2, right).clamp(0.0, 10.0)
        return target if seconds.zero?
        target + (previous - target) * ::Math.exp(-1.0 / (seconds * rate))
      end

      private def convert(op, right)
        value = input(0, right)
        case op
        when .map_range?
          map_range(value, right)
        when .quantize?
          step = input(1, right).clamp(0.0, 20000.0)
          return value if step < 1e-9
          origin = input(2, right)
          origin + ((value - origin) / step).round * step
        when .note_to_frequency?
          input(1, right).clamp(400.0, 480.0) * (2.0 ** ((value.clamp(0.0, 127.0) - 69.0) / 12.0))
        when .semitones_to_ratio?
          2.0 ** (value.clamp(-48.0, 48.0) / 12.0)
        else
          VolumeControl.db_to_linear(value.clamp(-120.0, 24.0)).to_f64
        end
      end

      private def map_range(value, right)
        low = input(1, right)
        high = input(2, right)
        start = input(3, right)
        # Modulated endpoints can cross or coincide on a single frame.
        return start if high == low
        progress = ((value - low) / (high - low)).clamp(0.0, 1.0)
        curve = input(5, right).clamp(0.1, 8.0)
        progress = progress ** curve unless curve == 1.0
        start + (input(4, right) - start) * progress
      end

      private def step_adsr(frame, rate)
        hit = event(4, frame) || (frame.zero? && !@input[4])
        if adsr = @adsr
          @left = @right = adsr.step(frame, rate, hit, event(5, frame)) { |index| input(index) }
        end
      end

      private def step_parameter
        if driver = @input[0]
          @value = driver.left.clamp(@node.values[1], @node.values[2])
        elsif @remaining > 0
          @value += (@target - @value) / @remaining
          @remaining -= 1
        end
        @left = @right = @value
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

      private def sample_clip(frame, rate)
        if event(3, frame)
          stop_clip(@stopped, frame) if @playing
          return
        elsif event(2, frame)
          @phase = 0.0
          @playing = true
          @looping = @node.values[1] >= 0.5
        end
        return unless @playing
        @looping = false if event(4, frame)
        if stream = @stream
          interpolate(stream, stream.region, rate, rate, frame)
        elsif (clip = @clip) && (region = @region)
          interpolate(clip, region, clip.sample_rate, rate, frame)
        end
      end

      private def stop_clip(pulse, frame)
        @left = @right = 0.0
        @playing = false
        pulse.try(&.fire(frame))
      end

      private def pair(clip : Sound, index)
        return if index >= clip.frames
        offset = index.to_i * 2
        pcm = clip.samples
        {pcm[offset], pcm[offset + 1]}
      end

      private def pair(stream : ClipStream, index)
        stream.at(index)
      end

      private def interpolate(clip, region, clip_rate, rate, frame)
        # Phase is relative to the trim start, even after a retrigger.
        limit = @looping ? region.loop_limit : region.limit
        i = region.first + @phase.to_i64
        a = pair(clip, i) if i < limit
        unless a
          raise Error.new("Trim starts past end of #{@node.id}") if region.first >= clip.frames
          return stop_clip(@finished, frame) unless @looping
          span = {limit, clip.frames}.min - region.loop_first
          raise Error.new("Loop starts past end of #{@node.id}") unless span > 0
          @looped.try(&.fire(frame))
          offset = region.loop_first - region.first
          @phase = offset + (@phase - offset) % span
          i = region.first + @phase.to_i64
          a = pair(clip, i) || raise Error.new("Patch clip ended on rewind")
        end
        b = pair(clip, i + 1) if i + 1 < limit
        b ||= pair(clip, region.loop_first) if @looping
        b ||= a
        t = @phase - (i - region.first)
        @left = a[0].to_f64 * (1.0 - t) + b[0].to_f64 * t
        @right = a[1].to_f64 * (1.0 - t) + b[1].to_f64 * t
        @phase += input(0).clamp(0.05, 4.0) * clip_rate / rate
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

    MAX_HITS = 256

    getter frame = 0_i64
    @finished = false

    def finished? : Bool
      @finished
    end

    getter patch : SoundPatch
    @units = [] of Unit
    @events = {} of String => Pulse
    @triggers = {} of String => Unit
    @parameters = {} of String => Unit
    @rng : Random
    @streams = [] of ClipStream
    @stream_rate : Int32?
    private record Move, frame : Int32, unit : Unit, value : Float64, ramp : Int32
    @moves : Array(Move)?
    @next_move = -1
    @preset_rate : Int32?
    @preset_limit : Int32?

    def initialize(@patch : SoundPatch, clips : Hash(String, Sound) = {} of String => Sound,
                   *, streams : Hash(String, MusicStream) = {} of String => MusicStream,
                   preset : (String | PatchPreset)? = nil)
      @rng = Random.new(@patch.seed.to_u64!)
      @patch.program.each do |node|
        unit = Unit.new(node, @units, clips, streams, @events, @patch.seed)
        @triggers[node.id] = unit if node.live_trigger?
        @parameters[node.id] = unit if node.live_parameter?
        unit.stream.try { |stream| @streams << stream }
        @units << unit
      end
      # Preserve the ability to set disconnected top-level defaults.
      (@patch.output + 1...@patch.nodes.size).each do |index|
        node = @patch.nodes[index]
        @parameters[node.id] = Unit.new(node, @units, clips, streams, @events, @patch.seed) if node.op.parameter?
      end
      apply_preset(preset.is_a?(String) ? @patch.preset(preset) : preset) if preset
    end

    private def apply_preset(preset)
      raise ArgumentError.new("Preset belongs to another sound patch") unless preset.patch.same?(@patch)
      @preset_rate = preset.sample_rate
      @preset_limit = preset.frames
      moves = [] of Move
      preset.each_move do |frame, name, value, ramp|
        unit = @parameters[name]
        if frame.zero?
          unit.set(value, 0)
        else
          moves << Move.new(frame, unit, value, ramp)
        end
      end
      preset.each_hit { |name, frame| trigger(name, at_frame: frame.to_i64) }
      @moves = moves.reverse!
      @next_move = moves.last?.try(&.frame) || -1
    end

    # Bound to this voice before playback. No allocation or control lookup
    # on the mixer thread, including simultaneous starts on multiple lanes.
    private def apply_moves
      moves = @moves || return
      while @frame == @next_move
        move = moves.pop
        move.unit.set(move.value, move.ramp)
        @next_move = moves.last?.try(&.frame) || -1
      end
    end

    def parameter(name : String, value : Number, frames : Int32 = 0) : Nil
      unit = @parameters[name]? || raise ArgumentError.new("Unknown patch parameter #{name}")
      unit.set(value.to_f64, frames)
    end

    def trigger(name : String, *, at_frame : Int64? = nil) : Nil
      unit = @triggers[name]? || raise ArgumentError.new("Unknown patch trigger #{name}")
      at = at_frame || @frame
      raise ArgumentError.new("Cannot schedule a trigger in the past") if at < @frame
      unit.schedule(at)
    end

    def trigger_state
      @events.transform_values(&.snapshot)
    end

    # Read a single meter without copying the entire graph's trigger history.
    def trigger_state(name : String)
      @events[name]?.try(&.snapshot)
    end

    private record Tap, trace : PatchProbe, unit : Unit?, pulse : Pulse? do
      def capture(frame, rate, finishing)
        if event = pulse
          # A finish pulse can be the first frame beyond the audible samples.
          value = event.last_frame == frame ? 1.0 : 0.0
          trace.record(frame, rate, value, value)
        elsif !finishing && (signal = unit)
          trace.record(frame, rate, signal.left, signal.right)
        end
      end
    end

    @tap : Tap?
    @reference_tap : Tap?

    def probe : PatchProbe?
      @tap.try(&.trace)
    end

    def reference_probe : PatchProbe?
      @reference_tap.try(&.trace)
    end

    # Resolve both taps before replacing either. They read the same rendered
    # frame, including when the graph contains random or streamed sources.
    def probe(name : String, *, capacity : Int32 = 4096, reference : String? = nil) : PatchProbe
      tap = resolve_tap(name, capacity)
      @reference_tap = reference.try { |id| resolve_tap(id, capacity) }
      @tap = tap
      tap.trace
    end

    # A subpatch's last expanded instruction is its output. Event ports
    # use the same qualified names as trigger_state.
    private def resolve_tap(name, capacity)
      pulse = @events[name]?
      unless pulse
        prefix = "#{name}."
        unit = @units.reverse_each.find { |item| item.node.id == name || item.node.id.starts_with?(prefix) }
        raise ArgumentError.new("Unknown or inactive patch signal #{name}") unless unit
      end
      Tap.new(PatchProbe.new(name, !!pulse, capacity), unit, pulse)
    end

    def clear_probe : Nil
      @tap = @reference_tap = nil
    end

    def stream_count : Int32
      @streams.size
    end

    def stream_buffer_bytes : Int64
      @streams.sum(0_i64, &.buffer_bytes)
    end

    def close : Nil
      @finished = true
      @streams.each(&.close)
    end

    # Open on the mixer owner, never on the thread queuing a play request.
    private def prepare_streams(rate)
      if @stream_rate
        raise ArgumentError.new("Cannot change patch stream rate") unless @stream_rate == rate
        return
      end
      @streams.each(&.open(rate))
      @stream_rate = rate
    end

    private def frame_limit(sample_rate)
      if rate = @preset_rate
        raise ArgumentError.new("Patch preset sample rate mismatch") unless rate == sample_rate
        @preset_limit
      elsif @patch.duration > 0
        (@patch.duration * sample_rate).round.to_i64
      end
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      Audio.check_rate(sample_rate)
      raise ArgumentError.new("Expected stereo samples") if output.size.odd?
      return 0 if @finished || output.empty?
      limit = frame_limit(sample_rate)
      prepare_streams(sample_rate) unless @streams.empty?
      count = output.size // 2
      if limit
        count = {count, limit - @frame}.min.clamp(0, count).to_i
      end
      last = @units.last
      count.times do |i|
        apply_moves if @frame == @next_move
        @units.each(&.step(@frame, sample_rate, @rng))
        # Like duration, only the outer Output controls the voice lifetime.
        finishing = last.finish?(@frame)
        if tap = @tap
          tap.capture(@frame, sample_rate, finishing)
          @reference_tap.try(&.capture(@frame, sample_rate, finishing))
        end
        if finishing
          close
          return i
        end
        output[i * 2] = last.left.to_f32
        output[i * 2 + 1] = last.right.to_f32
        @frame += 1
      end
      close if limit && @frame >= limit
      count
    rescue ex
      close
      raise ex
    end
  end
end
