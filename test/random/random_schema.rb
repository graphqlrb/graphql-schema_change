# frozen_string_literal: true

# A random schema as plain data, which writes operations on itself and changes itself.
class RandomSchema
  LITERALS = {"Int" => "1", "Float" => "1.5", "String" => '"s"', "Boolean" => "true", "ID" => '"i"', "Stamp" => '"t"'}.freeze
  NAMES = %w[a b c d e f].freeze
  ROOTS = %w[Query Mutation].freeze

  def initialize(random)
    @random = random
    @types = {"Color" => {kind: :enum, values: %w[RED GREEN BLUE]}, "Stamp" => {kind: :scalar}}
    add_inputs
    add_objects
    @directives = {"mark" => {on: %w[FIELD INLINE_FRAGMENT], repeatable: true, arguments: arguments(2)}}
  end

  def initialize_copy(other)
    super
    @types, @directives = Marshal.load(Marshal.dump([@types, @directives]))
  end

  def to_s(shuffle: false)
    order = ->(items) { shuffle ? items.to_a.shuffle(random: @random) : items }
    inputs = ->(all) { order.(all).map { |name, item| "#{name}: #{item[:type]}#{" = #{item[:default]}" if item[:default]}" }.join(" ") }
    given = ->(all) { "(#{inputs.(all)})" if all.any? }
    fields = ->(all) { order.(all).map { |name, field| "#{name}#{given.(field[:arguments])}: #{field[:type]}" }.join(" ") }
    types = order.(@types).map do |name, type|
      case type[:kind]
      when :object, :interface
        interfaces = " implements #{order.(type[:interfaces]).join(" & ")}" if type[:interfaces].any?
        "#{(type[:kind] == :object) ? "type" : "interface"} #{name}#{interfaces} { #{fields.(type[:fields])} }"
      when :input then "input #{name}#{" @oneOf" if type[:one_of]} { #{inputs.(type[:fields])} }"
      when :union then "union #{name} = #{order.(type[:members]).join(" | ")}"
      when :enum then "enum #{name} { #{order.(type[:values]).join(" ")} }"
      else "scalar #{name}"
      end
    end
    directives = @directives.map do |name, directive|
      "directive @#{name}#{given.(directive[:arguments])}#{" repeatable" if directive[:repeatable]} on #{directive[:on].join(" | ")}"
    end
    [*types, *directives].join("\n")
  end

  # An operation that is valid most of the time.
  def operation(name)
    @variables = {}
    @fragments = {}
    @operation = name
    root = (@types.key?("Mutation") && chance(0.2)) ? "Mutation" : "Query"
    body = selection(root, 0)
    variables = "(#{@variables.map { |variable, type| "$#{variable}: #{type}" }.join(" ")})" if @variables.any?
    ["#{root.downcase} #{name}#{variables} #{body}", *@fragments.values].join("\n")
  end

  # The result can be an invalid schema, or the same one.
  def change
    name = pick(@types.keys)
    case @random.rand(12)
    when 0 then remove(name) unless name == "Query"
    when 1 then change_kind(name)
    when 2 then change_members(@types[name])
    when 3 then change_directive(@directives["mark"]) if @directives.any?
    when 4 then change_interfaces(@types[name]) if objects.include?(name)
    else change_field(@types[name])
    end
  end

  private

  def chance(probability) = @random.rand < probability
  def pick(items) = items.to_a.sample(random: @random)
  def some(items, count) = items.to_a.sample(count, random: @random)
  def of_kind(*kinds) = @types.select { |_, type| kinds.include?(type[:kind]) }.keys - ROOTS
  def objects = of_kind(:object)
  def composites = of_kind(:object, :interface, :union)
  def leaves = LITERALS.keys - ["Stamp"] + of_kind(:scalar, :enum)
  def named(type) = type.delete("[]!")

  def wrap(type)
    type = "#{type}!" if chance(0.4)
    type = "[#{type}]#{"!" if chance(0.4)}" if chance(0.2)
    type
  end

  def add_inputs
    @types["InB"] = {kind: :input, fields: {"b" => {type: "String"}}}
    @types["InA"] = {kind: :input, fields: {"a" => {type: "Int"}, **arguments(3)}}
    @types["InB"][:fields].merge!(arguments(3))
    @types["InO"] = {kind: :input, one_of: true, fields: {"a" => {type: "Int"}, "b" => {type: "InA"}}}
  end

  def add_objects
    %w[Ia Ib].each { |name| @types[name] = {kind: :interface, interfaces: []} }
    %w[A B C].each { |name| @types[name] = {kind: :object, interfaces: %w[Ia Ib].select { chance(0.5) }} }
    @types["U"] = {kind: :union, members: some(objects, 2)}
    %w[Ia Ib].each { |name| @types[name][:fields] = {name.downcase => field} }
    objects.each do |name|
      @types[name][:fields] = some(NAMES, 4).to_h { |key| [key, field] }
      @types[name][:interfaces].each { |interface| implement(@types[name], interface) }
    end
    fields = [*some(composites, 4), "A"].zip(NAMES).to_h { |type, key| [key, {type: wrap(type), arguments: arguments(1)}] }
    @types["Query"] = {kind: :object, interfaces: [], fields: fields}
    @types["Mutation"] = {kind: :object, interfaces: [], fields: {"a" => field}} if chance(0.5)
  end

  def implement(type, interface)
    type[:fields].merge!(Marshal.load(Marshal.dump(@types[interface][:fields])))
  end

  def field = {type: wrap(pick(chance(0.6) ? leaves : composites)), arguments: chance(0.4) ? arguments(2) : {}}
  def arguments(max) = some(NAMES, @random.rand(max + 1)).to_h { |name| [name, argument] }

  def argument
    type = wrap(chance(0.6) ? pick(leaves) : "InB")
    type = type.delete_suffix("!") if named(type) == "InB" # so that finite values exist
    {type: type, default: ("1" if type.delete("!") == "Int" && chance(0.5))}
  end

  # Operations

  def possible(name)
    type = @types.fetch(name)
    return type.fetch(:members) if type[:kind] == :union

    (type[:kind] == :object) ? [name] : objects.select { |object| @types[object][:interfaces].include?(name) }
  end

  def selection(name, depth)
    parts = some(@types[name][:fields], 1 + @random.rand(3)).filter_map do |key, field|
      composite = composites.include?(named(field[:type]))
      next if composite && depth > 3

      "#{"x#{@random.rand(9)}: " if chance(0.2)}#{key}#{given(field[:arguments])}#{mark("FIELD")} " \
        "#{selection(named(field[:type]), depth + 1) if composite}"
    end
    parts << "__typename" if parts.empty? || chance(0.2)
    parts << fragment(pick([name, *composites].select { |other| possible(other).intersect?(possible(name)) } + [name]), depth) if depth < 3 && chance(0.4)
    "{ #{parts.join(" ")} }"
  end

  def fragment(type, depth)
    return "... on #{type}#{mark("INLINE_FRAGMENT")} #{selection(type, depth + 1)}" if chance(0.6)

    name = "#{@operation}F#{@fragments.size}"
    @fragments[name] = nil # taken
    @fragments[name] = "fragment #{name} on #{type} #{selection(type, depth + 2)}"
    "...#{name}"
  end

  def mark(location)
    directive = @directives["mark"]
    return unless directive && directive[:on].include?(location) && chance(0.15)

    " @mark#{given(directive[:arguments])}" * ((directive[:repeatable] && chance(0.4)) ? 2 : 1)
  end

  def needed?(input) = input[:type].end_with?("!") && !input[:default]

  def given(arguments)
    values = arguments.select { |_, argument| needed?(argument) || chance(0.5) }.map do |name, argument|
      "#{name}: #{chance(0.35) ? variable(argument[:type]) : literal(argument[:type])}"
    end
    "(#{values.join(" ")})" if values.any?
  end

  def variable(type)
    name = "v#{@variables.size}"
    @variables[name] = (type.end_with?("!") || chance(0.7)) ? type : "#{type}!"
    "$#{name}"
  end

  def literal(type, depth = 0)
    return "null" if !type.end_with?("!") && chance(0.1)

    type = type.delete_suffix("!")
    return "[#{Array.new((depth > 2) ? 0 : @random.rand(3)) { literal(type[1..-2], depth + 1) }.join(" ")}]" if type.start_with?("[")
    return LITERALS.fetch(type) unless @types.key?(type) && type != "Stamp"

    found = @types.fetch(type)
    return pick(found[:values]) if found[:kind] == :enum

    fields = found[:fields].select { |_, input| needed?(input) || (depth < 2 && chance(0.4)) }
    "{#{fields.map { |name, input| "#{name}: #{literal(input[:type], depth + 1)}" }.join(" ")}}"
  end

  # Changes

  def remove(name)
    @types.delete(name)
    gone = ->(inputs) { inputs.reject! { |_, input| named(input[:type]) == name } }
    @types.each_value do |type|
      type[:interfaces]&.delete(name)
      type[:members]&.delete(name)
      gone.(type[:fields]) if type[:fields]
      type[:fields]&.each_value { |field| gone.(field[:arguments]) if field[:arguments] }
    end
    @directives.each_value { |directive| gone.(directive[:arguments]) }
  end

  def change_kind(name)
    case @types[name][:kind]
    when :scalar then @types[name] = {kind: :enum, values: %w[ONE]}
    when :enum, :union then @types[name] = {kind: :scalar}
    when :input then @types[name][:one_of] = !@types[name][:one_of]
    end
  end

  def change_members(type)
    list, added = type[:values] ? [type[:values], "NEW"] : [type[:members], pick(objects)]
    return unless list

    chance(0.7) ? list.delete(pick(list)) : list.replace(list | [added])
  end

  def change_directive(directive)
    case @random.rand(4)
    when 0 then @directives.clear
    when 1 then directive[:on].delete(pick(directive[:on]))
    when 2 then directive[:repeatable] = !directive[:repeatable]
    else change_input(directive[:arguments])
    end
  end

  def change_interfaces(type)
    interface = pick(of_kind(:interface)) or return
    return if type[:interfaces].delete(interface)

    type[:interfaces] << interface
    implement(type, interface)
  end

  def change_field(type)
    return unless type[:fields]&.any?
    return change_input(type[:fields]) if type[:kind] == :input

    name, found = pick(type[:fields])
    case @random.rand(5)
    when 0 then type[:fields].delete(name)
    when 1 then found[:type] = other_type(found[:type]) { field[:type] }
    when 2 then type[:fields]["new"] = field
    else change_input(found[:arguments])
    end
  end

  def change_input(inputs)
    name, found = pick(inputs)
    return inputs["new"] = argument if found.nil? || chance(0.25)

    case @random.rand(4)
    when 0 then inputs.delete(name)
    when 1 then found[:default] = found[:default] ? nil : LITERALS[found[:type].delete("!")]
    else
      found[:type] = other_type(found[:type]) { argument[:type] }
      found[:default] = nil unless found[:type].delete("!") == "Int"
    end
  end

  def other_type(type)
    case @random.rand(3)
    when 0 then type.end_with?("!") ? type.delete_suffix("!") : "#{type}!"
    when 1 then type.start_with?("[") ? type[/\A\[(.*)\]!?\z/, 1] : "[#{type}]"
    else yield
    end
  end
end
