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

  enum PatchOp
    Parameter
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
    Add
    Multiply
    Mix
    LowPass
    HighPass
    Drive
    Pan
    Output

    def event?
      trigger? || trigger_repeat? || trigger_delay? || trigger_merge?
    end

    def output_type
      event? ? "trigger" : "signal"
    end

    def category : String
      return "Trigger" if event?
      case self
      when .parameter?, .lfo?, .envelope?               then "Control"
      when .sine?, .triangle?, .pulse?, .noise?, .clip? then "Source"
      when .add?, .multiply?, .mix?                     then "Math"
      when .output?                                     then "Output"
      else                                                   "Process"
      end
    end

    def pins : Array(PatchPin)
      signal = PatchPin.new("signal", 0.0, -1.0, 1.0)
      hz = PatchPin.new("frequency", 440.0, 0.0, 20000.0, 1.0)
      case self
      in .trigger?
        [PatchPin.new("on_play", 0.0, 0.0, 1.0, 1.0, false)]
      in .trigger_repeat?
        [PatchPin.event("start"), PatchPin.event("stop"), PatchPin.new("interval", 0.5, 0.001, 60.0, 0.001)]
      in .trigger_delay?
        [PatchPin.event, PatchPin.event("cancel"), PatchPin.new("delay", 0.25, 0.0, 60.0, 0.001)]
      in .trigger_merge?
        [PatchPin.event("a"), PatchPin.event("b")]
      in .parameter?
        [PatchPin.new("value", 0.5, -20000.0, 20000.0, connect: false),
         PatchPin.new("minimum", 0.0, -20000.0, 20000.0, connect: false),
         PatchPin.new("maximum", 1.0, -20000.0, 20000.0, connect: false)]
      in .sine?, .triangle? then [hz]
      in .pulse?            then [hz, PatchPin.new("width", 0.5, 0.01, 0.99)]
      in .noise?            then [] of PatchPin
      in .clip?             then [PatchPin.new("speed", 1.0, 0.05, 4.0), PatchPin.new("loop", 0.0, 0.0, 1.0, 1.0, false), PatchPin.event]
      in .lfo?              then [PatchPin.new("frequency", 2.0, 0.0, 100.0), PatchPin.new("depth", 0.5, 0.0, 1.0)]
      in .envelope?         then [PatchPin.new("attack", 0.01, 0.0, 10.0), PatchPin.new("decay", 0.6, 0.0, 10.0), PatchPin.event]
      in .add?, .multiply?, .mix?
        list = [PatchPin.new("a", 0.0, -20000.0, 20000.0), PatchPin.new("b", multiply? ? 1.0 : 0.0, -20000.0, 20000.0)]
        list << PatchPin.new("blend", 0.5, 0.0, 1.0) if mix?
        list
      in .low_pass?, .high_pass? then [signal, PatchPin.new("cutoff", 1400.0, 1.0, 20000.0, 1.0)]
      in .drive?                 then [signal, PatchPin.new("amount", 1.0, 0.0, 32.0)]
      in .pan?                   then [signal, PatchPin.new("position", 0.0, -1.0, 1.0)]
      in .output?                then [signal, PatchPin.new("gain", 0.2, 0.0, 1.0)]
      end
    end
  end

  record PatchNode, id : String, op : PatchOp, values : Array(Float64), inputs : Array(Int32), clip : String?

  # Compiles the document once into dependency order. Disconnected nodes
  # are also validated, but only the output's dependencies run per sample.
  class SoundPatch
    FORMAT = "garnet-sound-patch-v1"
    LIMIT  = 128
    getter duration : Float64
    getter bus : String
    getter seed : Int64
    getter nodes = [] of PatchNode
    getter output : Int32
    @tree : JSON::Any
    @raw : Hash(String, JSON::Any)
    @links = {} of Tuple(String, String) => String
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

    private def initialize(@tree : JSON::Any)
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
      root = validate_nodes
      @tree["edges"].as_a.each { |edge| connect(edge) }
      @output = -1
      @output = compile(root)
      @raw.each_key { |id| compile(id) }
    end

    private def number(value)
      value ? (value.as_f? || value.as_i64.to_f64) : 0.0
    end

    private def kind(id)
      raw = @raw[id]? || raise ArgumentError.new("Unknown patch node #{id}")
      name = raw["type"].as_s
      PatchOp.values.find { |op| op.to_s.underscore == name } || raise ArgumentError.new("Unknown patch type #{name}")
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
      raise ArgumentError.new("Invalid output #{source}.#{port}") if port != "out" || kind(source).output?
      pin = kind(target).pins.find { |entry| entry.name == input && entry.connect }
      raise ArgumentError.new("Invalid input #{target}.#{input}") unless pin
      unless pin.trigger == kind(source).event?
        raise ArgumentError.new("Cannot wire #{kind(source).output_type} to #{pin.port_type} input #{target}.#{input}")
      end
      key = {target, input}
      raise ArgumentError.new("Multiple sources for #{target}.#{input}") if @links.has_key?(key)
      @links[key] = source
    end

    private def compile(id : String) : Int32
      return @indices[id] if @indices.has_key?(id)
      raise ArgumentError.new("Signal cycle at #{id}") unless @visiting.add?(id)
      op = kind(id)
      props = @raw[id]["properties"]?.try(&.as_h) || {} of String => JSON::Any
      pins = op.pins
      values = read_values(id, op, pins, props)
      inputs = pins.map do |pin|
        source = @links[{id, pin.name}]?
        source ? compile(source) : -1
      end
      clip = props["clip"]?.try(&.as_s)
      raise ArgumentError.new("Select a clip for #{id}") if op.clip? && !clip.try(&.presence)
      @visiting.delete(id)
      @nodes << PatchNode.new(id, op, values, inputs, clip)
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
