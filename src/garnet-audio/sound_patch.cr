require "json"
require "./sound_source"

module Garnet::Audio
  # The editor builds its pins and value controls from this same catalogue.
  record PatchPin, name : String, default : Float64, min : Float64, max : Float64, step : Float64 = 0.01, connect : Bool = true, trigger : Bool = false do
    def self.event(name = "trigger")
      new(name, 0.0, 0.0, 0.0, trigger: true)
    end

    def port_type
      trigger ? "trigger" : "signal"
    end
  end

  PATCH_ROUTE_STEPS = {"a", "b", "c", "d", "e", "f", "g", "h"}

  enum PatchOp
    Parameter
    Subpatch
    Trigger
    TriggerRepeat
    TriggerDelay
    TriggerMerge
    Sine
    Triangle
    Pulse
    Noise
    Clip
    Lfo
    Envelope
    Adsr
    Add
    Multiply
    Mix
    LowPass
    HighPass
    Drive
    Pan
    Output
    MapRange
    Quantize
    Smooth
    SampleHold
    NoteToFrequency
    SemitonesToRatio
    DbToGain
    Threshold
    TriggerBranch
    TriggerSequence
    TriggerShuffle

    # Routers hold a numeric output alongside their named trigger outputs.
    def routing?
      threshold? || trigger_branch? || trigger_sequence? || trigger_shuffle?
    end

    def route_ports
      case self
      when .threshold?                           then %w[rise fall]
      when .trigger_branch?                      then %w[yes no]
      when .trigger_sequence?, .trigger_shuffle? then PATCH_ROUTE_STEPS.to_a << "done"
      else                                            [] of String
      end
    end

    def event?
      trigger? || trigger_repeat? || trigger_delay? || trigger_merge?
    end

    def output_type
      event? ? "trigger" : "signal"
    end

    # Clips, envelopes and routers produce signals and timing events. The editor and
    # compiler use the same names and types for all source ports.
    def output_ports : Hash(String, String)
      return {} of String => String if output?
      ports = {"out" => output_type}
      if clip?
        ports["finished"] = "trigger"
        ports["looped"] = "trigger"
        ports["stopped"] = "trigger"
      elsif adsr?
        ports["peak"] = "trigger"
        ports["sustained"] = "trigger"
        ports["finished"] = "trigger"
      elsif routing?
        route_ports.each { |port| ports[port] = "trigger" }
      end
      ports
    end

    def category : String
      return "Trigger" if event? || routing?
      case self
      when .parameter?, .lfo?, .envelope?, .adsr?, .smooth?, .sample_hold? then "Control"
      when .sine?, .triangle?, .pulse?, .noise?, .clip?                    then "Source"
      when .add?, .multiply?, .mix?, .map_range?, .quantize?               then "Math"
      when .note_to_frequency?, .semitones_to_ratio?, .db_to_gain?         then "Convert"
      when .output?                                                        then "Output"
      else                                                                      "Process"
      end
    end

    def pins : Array(PatchPin)
      signal = PatchPin.new("signal", 0.0, -1.0, 1.0)
      hz = PatchPin.new("frequency", 440.0, 0.0, 20000.0, 1.0)
      case self
      in .subpatch? then [] of PatchPin # The definition supplies the ports.
      in .trigger?
        [PatchPin.new("on_play", 0.0, 0.0, 1.0, 1.0, false)]
      in .trigger_repeat?
        [PatchPin.event("start"), PatchPin.event("stop"), PatchPin.new("interval", 0.5, 0.001, 60.0, 0.001)]
      in .trigger_delay?
        [PatchPin.event, PatchPin.event("cancel"), PatchPin.new("delay", 0.25, 0.0, 60.0, 0.001)]
      in .trigger_merge?
        [PatchPin.event("a"), PatchPin.event("b")]
      in .threshold?
        [control("signal"), control("threshold", 0.5), PatchPin.new("hysteresis", 0.0, 0.0, 20000.0)]
      in .trigger_branch?
        [PatchPin.event, PatchPin.new("condition", 0.0, 0.0, 1.0)]
      in .trigger_sequence?, .trigger_shuffle?
        [PatchPin.event, PatchPin.event("reset"), PatchPin.new("steps", 4.0, 1.0, PATCH_ROUTE_STEPS.size.to_f64, 1.0)]
      in .parameter?
        [PatchPin.new("value", 0.5, -20000.0, 20000.0, connect: false),
         PatchPin.new("minimum", 0.0, -20000.0, 20000.0, connect: false),
         PatchPin.new("maximum", 1.0, -20000.0, 20000.0, connect: false)]
      in .sine?, .triangle? then [hz]
      in .pulse?            then [hz, PatchPin.new("width", 0.5, 0.01, 0.99)]
      in .noise?            then [] of PatchPin
      in .clip?
        pins = [PatchPin.new("speed", 1.0, 0.05, 4.0), PatchPin.new("loop", 0.0, 0.0, 1.0, 1.0, false),
                PatchPin.event, PatchPin.event("stop"), PatchPin.event("release")]
        PatchClipRange::FIELDS.each { |field| pins << PatchPin.new(field, 0.0, 0.0, 86400.0, 0.001, false) }
        pins
      in .lfo?      then [PatchPin.new("frequency", 2.0, 0.0, 100.0), PatchPin.new("depth", 0.5, 0.0, 1.0)]
      in .envelope? then [PatchPin.new("attack", 0.01, 0.0, 10.0), PatchPin.new("decay", 0.6, 0.0, 10.0), PatchPin.event]
      in .adsr?
        [PatchPin.new("attack", 0.01, 0.0, 10.0, 0.001),
         PatchPin.new("decay", 0.1, 0.0, 10.0, 0.001),
         PatchPin.new("sustain", 0.65, 0.0, 1.0),
         PatchPin.new("release", 0.25, 0.0, 10.0, 0.001),
         PatchPin.event, PatchPin.event("note_off"),
         PatchPin.new("attack_curve", 1.0, 0.1, 8.0),
         PatchPin.new("decay_curve", 1.0, 0.1, 8.0),
         PatchPin.new("release_curve", 1.0, 0.1, 8.0)]
      in .add?, .multiply?, .mix?
        list = [PatchPin.new("a", 0.0, -20000.0, 20000.0), PatchPin.new("b", multiply? ? 1.0 : 0.0, -20000.0, 20000.0)]
        list << PatchPin.new("blend", 0.5, 0.0, 1.0) if mix?
        list
      in .map_range?
        [control("signal"), control("input_min"), control("input_max", 1.0),
         control("output_min"), control("output_max", 1.0), PatchPin.new("curve", 1.0, 0.1, 8.0)]
      in .quantize?
        [control("signal"), PatchPin.new("step", 1.0, 0.0, 20000.0), control("origin")]
      in .smooth?
        [control("signal"), PatchPin.new("rise", 0.01, 0.0, 10.0, 0.001), PatchPin.new("fall", 0.01, 0.0, 10.0, 0.001)]
      in .sample_hold?
        [control("signal"), PatchPin.event]
      in .note_to_frequency?
        [PatchPin.new("note", 69.0, 0.0, 127.0), PatchPin.new("tuning", 440.0, 400.0, 480.0)]
      in .semitones_to_ratio?
        [PatchPin.new("semitones", 0.0, -48.0, 48.0)]
      in .db_to_gain?
        [PatchPin.new("decibels", 0.0, -120.0, 24.0, 0.1)]
      in .low_pass?, .high_pass? then [signal, PatchPin.new("cutoff", 1400.0, 1.0, 20000.0, 1.0)]
      in .drive?                 then [signal, PatchPin.new("amount", 1.0, 0.0, 32.0)]
      in .pan?                   then [signal, PatchPin.new("position", 0.0, -1.0, 1.0)]
      in .output?                then [signal, PatchPin.new("gain", 0.2, 0.0, 1.0), PatchPin.event("finish")]
      end
    end

    private def control(name, default = 0.0)
      PatchPin.new(name, default, -20000.0, 20000.0)
    end
  end

  # Store absolute seconds in the document. Resolve half-open frame ranges
  # once at the PCM or decoder rate, including clips inside subpatches.
  struct PatchClipRange
    FIELDS = %w[start_time end_time loop_start loop_end]
    getter first : Int64, limit : Int64, loop_first : Int64, loop_limit : Int64

    def initialize(node : PatchNode, rate : Int32)
      values = node.values
      @first = (values[5] * rate).round.to_i64
      @limit = values[6].zero? ? Int64::MAX : (values[6] * rate).round.to_i64
      @loop_first = values[7].zero? ? @first : (values[7] * rate).round.to_i64
      @loop_limit = values[8].zero? ? @limit : (values[8] * rate).round.to_i64
      unless @first <= @loop_first < @loop_limit <= @limit
        raise ArgumentError.new("Set a nonempty loop inside the trimmed clip for #{node.id}")
      end
    end
  end

  record PatchNode, id : String, op : PatchOp, values : Array(Float64), inputs : Array(Int32), clip : String?, definition : String? = nil, source_ports : Array(String)? = nil do
    def source_port(input : Int32) : String
      source_ports.try(&.[input]) || "out"
    end

    # A parent wire takes ownership of a child control.
    def live_parameter?
      op.parameter? && inputs[0] < 0
    end

    def live_trigger?
      op.trigger? && inputs[0] < 0
    end
  end

  # Compiles the document once into dependency order. Disconnected nodes
  # are also validated, but only the output's dependencies run per sample.
  class SoundPatch
    FORMAT    = "garnet-sound-patch-v1"
    LIMIT     = 128
    MAX_DEPTH =   8
    getter program = [] of PatchNode
    getter subpatches = {} of String => SoundPatch
    getter ports = [] of PatchPin
    getter duration : Float64
    getter bus : String
    getter seed : Int64
    getter nodes = [] of PatchNode
    getter output : Int32
    @tree : JSON::Any
    @raw : Hash(String, JSON::Any)
    @links = {} of Tuple(String, String) => Tuple(String, String)
    @indices = {} of String => Int32
    @visiting = Set(String).new

    def self.from_json(source : String | JSON::Any) : self
      new(source.is_a?(String) ? JSON.parse(source) : source.clone)
    rescue KeyError | TypeCastError | OverflowError
      raise ArgumentError.new("Invalid sound patch fields")
    end

    def self.load(source : Content::Source) : self
      from_json(source.open(&.gets_to_end))
    end

    def to_json_any : JSON::Any
      @tree.clone
    end

    def to_json : String
      @tree.to_pretty_json + "\n"
    end

    protected def initialize(@tree : JSON::Any, depth = 0)
      unless @tree["format"].as_s == FORMAT && @tree["version"].as_i == 1
        raise ArgumentError.new("Unsupported sound patch format or version")
      end
      @duration = number(@tree["duration"]?)
      raise ArgumentError.new("Duration must be 0..600 seconds") unless (0.0..600.0).includes?(@duration)
      @bus = @tree["bus"]?.try(&.as_s) || "sfx"
      raise ArgumentError.new("Select a sound patch bus") if @bus.blank?
      @seed = @tree["seed"]?.try(&.as_i64) || 1_i64
      @raw = @tree["nodes"].as_h
      raise ArgumentError.new("Sound patch limit is #{LIMIT} nodes") if @raw.size > LIMIT
      @output = -1
      read_subpatches(depth)
      root = validate_nodes
      @tree["edges"].as_a.each { |edge| connect(edge) }
      @output = compile(root)
      @raw.each_key { |id| compile(id) }
      expand
    end

    private def read_subpatches(depth)
      definitions = @tree["subpatches"]?.try(&.as_h) || return
      raise ArgumentError.new("Subpatch definition limit exceeded") if definitions.size > LIMIT
      definitions.each do |name, value|
        raise ArgumentError.new("Subpatch depth limit exceeded") if depth >= MAX_DEPTH
        raise ArgumentError.new("Invalid subpatch name") unless name.matches?(/\A[a-zA-Z0-9_:-]{1,96}\z/)
        value["source"]?.try(&.as_s)
        @subpatches[name] = SoundPatch.new(value["patch"], depth + 1)
      end
    end

    private def definition(id)
      name = @raw[id]["type"].as_s
      name[6..] if name.starts_with?("patch:")
    end

    def pins(id : String)
      op = kind(id)
      node_pins(op, definition(id))
    end

    private def node_pins(op, key)
      key ? @subpatches[key].ports : op.pins
    end

    # Keep canvas nodes intact. Only the compiled program is expanded.
    # Parent indices map to the last instruction of each child (its Output).
    private def expand
      if @subpatches.empty?
        @program = @nodes.first(@output + 1)
        @program.each { |node| expose(node) }
        return
      end

      indices = [] of Int32
      size = 0
      @nodes.each_with_index do |node, index|
        child = node.definition.try { |name| @subpatches[name] }
        size += child ? child.program.size : 1
        raise ArgumentError.new("Expanded patch limit is #{LIMIT} nodes") if size > LIMIT
        next if index > @output
        inputs = node.inputs.map { |source| source < 0 ? -1 : indices[source] }
        if child
          inline(child, node, inputs)
        else
          expose(node)
          @program << node.copy_with(inputs: inputs)
        end
        indices << @program.size - 1
      end
    end

    private def expose(node)
      if node.op.parameter?
        value, low, high = node.values
        @ports << PatchPin.new(node.id, value, low, high, (high - low) / 1000)
      elsif node.op.trigger?
        @ports << PatchPin.event(node.id)
      end
    end

    private def inline(child, instance, sources)
      offset = @program.size
      child.program.each do |unit|
        inputs = unit.inputs.map { |index| index < 0 ? -1 : offset + index }
        ports = unit.source_ports
        values = unit.values
        if pin = child.ports.index { |port| port.name == unit.id }
          inputs[0] = sources[pin]
          if unit.op.trigger?
            ports = [instance.source_port(pin)]
          end
          if unit.op.parameter?
            values = values.dup
            values[0] = instance.values[pin]
          end
        end
        @program << unit.copy_with(id: "#{instance.id}.#{unit.id}", inputs: inputs, values: values, source_ports: ports)
      end
    end

    private def number(value)
      value ? (value.as_f? || value.as_i64.to_f64) : 0.0
    end

    private def kind(id)
      raw = @raw[id]? || raise ArgumentError.new("Unknown patch node #{id}")
      name = raw["type"].as_s
      if key = definition(id)
        raise ArgumentError.new("Unknown subpatch #{key}") unless @subpatches.has_key?(key)
        return PatchOp::Subpatch
      end
      PatchOp.values.find { |op| !op.subpatch? && op.to_s.underscore == name } || raise ArgumentError.new("Unknown patch type #{name}")
    end

    private def validate_nodes
      roots = [] of String
      @raw.each_key do |id|
        raise ArgumentError.new("Invalid patch node ID #{id}") unless id.matches?(/\A[a-zA-Z0-9_:-]{1,128}\z/)
        roots << id if kind(id).output?
      end
      raise ArgumentError.new("A patch needs exactly one output") unless roots.size == 1
      roots.first
    end

    private def endpoint(raw)
      pair = raw.as_a
      raise ArgumentError.new("Expected a node and port") unless pair.size == 2
      {pair[0].as_s, pair[1].as_s}
    end

    private def connect(edge)
      source, port = endpoint(edge["from"])
      target, input = endpoint(edge["to"])
      type = kind(source).output_ports[port]? || raise ArgumentError.new("Invalid output #{source}.#{port}")
      pin = pins(target).find { |entry| entry.name == input && entry.connect }
      raise ArgumentError.new("Invalid input #{target}.#{input}") unless pin
      unless pin.port_type == type
        raise ArgumentError.new("Cannot wire #{type} to #{pin.port_type} input #{target}.#{input}")
      end
      key = {target, input}
      raise ArgumentError.new("Multiple sources for #{target}.#{input}") if @links.has_key?(key)
      @links[key] = {source, port}
    end

    private def compile(id : String) : Int32
      return @indices[id] if @indices.has_key?(id)
      raise ArgumentError.new("Signal cycle at #{id}") unless @visiting.add?(id)
      op = kind(id)
      props = @raw[id]["properties"]?.try(&.as_h) || {} of String => JSON::Any
      key = definition(id)
      pins = node_pins(op, key)
      values = read_values(id, op, pins, props)
      links = pins.map { |pin| @links[{id, pin.name}]? }
      inputs = links.map { |link| link ? compile(link[0]) : -1 }
      ports = links.map { |link| link ? link[1] : "out" } if links.any? { |link| link && link[1] != "out" }
      clip = props["clip"]?.try(&.as_s) if op.clip?
      raise ArgumentError.new("Select a clip for #{id}") if op.clip? && !clip.try(&.presence)
      @visiting.delete(id)
      node = PatchNode.new(id, op, values, inputs, clip, key, ports)
      PatchClipRange.new(node, SAMPLE_RATE) if clip
      @nodes << node
      @indices[id] = @nodes.size - 1
    end

    private def read_values(id, op, pins, props)
      props.each_key do |key|
        next if op.clip? && key == "clip"
        raise ArgumentError.new("Unknown property #{id}.#{key}") unless pins.any? { |pin| pin.name == key && !pin.trigger }
      end
      values = pins.map do |pin|
        raw = props[pin.name]?
        value = raw ? number(raw) : pin.default
        raise ArgumentError.new("Invalid value for #{id}.#{pin.name}") unless (pin.min..pin.max).includes?(value)
        value
      end
      if op.parameter? && !(values[1] < values[2] && values[1] <= values[0] <= values[2])
        raise ArgumentError.new("Set #{id} within its parameter range")
      end
      values
    end
  end
end
