# frozen_string_literal: true

# Changes random schemas, and compares what graphql-schema_change reports with what graphql-ruby says about random
# operations:
# - the operations that a change breaks are those that graphql-ruby accepts before and refuses after it
# - each of them has a cause, which is a breaking change and, of two changes in a row, the one that broke it
# - the order of the definitions in a schema makes no difference
# SEEDS=1..300 chooses the schemas. Those with a problem stay in tmp/random/<seed>.
require "fileutils"
require "graphql/schema_change"
require_relative "random_schema"

class RandomChange
  class Unusable < StandardError; end

  DIRECTORY = File.expand_path("../../tmp/random", __dir__)
  CONFLICT = "spec/overlapping-fields-can-be-merged" # a safe change to a non-null type can cause it
  STRICT = %i[allow_legacy_invalid_field_conflicts allow_legacy_invalid_return_type_conflicts
    allow_legacy_invalid_empty_selections_on_union].freeze

  def initialize(seed)
    @directory = File.join(DIRECTORY, seed.to_s)
    FileUtils.mkdir_p(@directory)
    @old = RandomSchema.new(Random.new(seed))
    @old_schema = build(@old)
    @between = changed(@old)
    @new = changed(@between)
    @between_schema, @new_schema = [@between, @new].map { |schema| build(schema) }
    @operations = Array.new(40) { |i| ["Op#{i}", @old.operation("Op#{i}").tr(" ", "\n")] }.select { |_, text| valid?(@old_schema, text) }.first(10).to_h
  end

  # Returns what is wrong.
  def problems
    documents = write("operations.graphql", @operations.values.join("\n"))
    result = compare(@old, @new, documents: @operations.any? ? [documents] : nil)
    broken = @operations.reject { |_, text| valid?(@new_schema, text) }.keys
    found = result.broken_operations.map { |entry| entry[:operation] }
    problems = []
    problems << "breaks #{broken}, but reports #{found}" unless broken.sort == found.sort
    problems << "the order of the definitions matters" unless shuffled(@old, @new) == changes(result)
    problems << "a schema in another order has changes" if shuffled(@old, @old).any?
    problems.concat(result.broken_operations.flat_map { |entry| blame(entry, result) })
  ensure
    FileUtils.rm_rf(@directory) if problems&.empty?
  end

  private

  # Makes three changes, without those that leave no valid schema.
  def changed(schema)
    3.times.inject(schema) do |current, _|
      current.dup.tap(&:change).tap { |other| compare(current, other) && build(other) }
    rescue Unusable
      current
    end
  end

  def blame(entry, result)
    name = entry[:operation]
    causes = result.changes.select { |change| change.broken_operations.any? { |other| other[:operation] == name } }
    return ["no cause for all errors of #{name}: #{entry[:errors].map { |error| error[:message] }}"] if entry[:unattributed]

    problems = []
    conflict = entry[:errors].all? { |error| error[:rule] == CONFLICT }
    problems << "only safe changes break #{name}" if causes.none?(&:breaking?) && !conflict
    problems << "#{name} is not related to its causes" unless causes.all? { |change| change.related_operations.any? { |use| use[:operation] == name } }
    if valid?(@between_schema, @operations.fetch(name))
      # An argument can get another type first, and that type can lose a value later. Both are causes.
      others = causes.reject { |change| change.type.match?(/(ARGUMENT|INPUT_FIELD)_TYPE_CHANGED\z/) }.map(&:coordinate) -
        last_changes.map(&:coordinate)
      problems << "#{others} did not break #{name}" if others.any?
    end
    problems
  end

  def last_changes = @last_changes ||= compare(@between, @new, prefix: "last_").changes
  def shuffled(old, new) = changes(compare(old, new, prefix: "shuffled_"))

  def changes(result)
    result.changes.map { |change| [change.type, change.coordinate, change.classification, change.old_value, change.new_value].map(&:to_s) }.sort
  end

  def compare(old, new, documents: nil, prefix: nil)
    files = {"old" => old.to_s, "new" => new.to_s(shuffle: prefix == "shuffled_")}.map { |name, text| write("#{prefix}#{name}.graphql", text) }
    result = GraphQL::SchemaChange.check(old: files.first, new: files.last, documents: documents)
    raise result.internal_error if result.internal_error
    raise Unusable if result.fatal?

    result
  end

  def write(name, text) = File.join(@directory, name).tap { |path| File.write(path, text) }

  def build(schema)
    GraphQL::Schema.from_definition(schema.to_s).tap do |built|
      STRICT.each { |rule| built.public_send(rule, false) if built.respond_to?(rule) }
    end
  rescue StandardError, SystemStackError # graphql-ruby 2.5 cannot build a directive that takes a recursive input
    raise Unusable
  end

  # The default warden hides types that no root type leads to.
  def valid?(schema, text)
    warden = GraphQL::Schema::Warden::NullWarden.new(context: GraphQL::Query::NullContext.instance, schema: schema)
    GraphQL::StaticValidation::Validator.new(schema: schema).validate(GraphQL::Query.new(schema, text, warden: warden))[:errors].empty?
  end
end

first, last = ENV.fetch("SEEDS", "1..300").split("..").map { |seed| Integer(seed) }
counts = Hash.new(0)
(first..(last || first)).each do |seed|
  problems = RandomChange.new(seed).problems
  problems.each { |problem| puts "seed #{seed}: #{problem}" }
  counts[problems.empty? ? :passed : :failed] += 1
rescue RandomChange::Unusable
  counts[:unusable] += 1
  FileUtils.rm_rf(File.join(RandomChange::DIRECTORY, seed.to_s))
rescue StandardError => error
  counts[:failed] += 1
  puts "seed #{seed}: #{error.class}: #{error.message}", error.backtrace.first(3)
end
puts "#{counts[:passed]} passed, #{counts[:unusable]} are no valid change, #{counts[:failed]} failed"
exit 1 if counts[:failed].positive? || counts[:passed].zero?
