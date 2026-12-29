# frozen_string_literal: true

module GraphQL
  module SchemaChange
    class Impact
      CAUSES = {
        "fields-on-correct-type" => %w[FIELD_REMOVED TYPE_REMOVED TYPE_KIND_CHANGED ROOT_OPERATION_TYPE_CHANGED FIELD_TYPE_CHANGED],
        "scalar-leafs" => %w[FIELD_TYPE_CHANGED TYPE_KIND_CHANGED],
        "known-argument-names" => %w[FIELD_TYPE_CHANGED ARGUMENT_REMOVED INPUT_FIELD_REMOVED DIRECTIVE_ARGUMENT_REMOVED ARGUMENT_TYPE_CHANGED INPUT_FIELD_TYPE_CHANGED DIRECTIVE_ARGUMENT_TYPE_CHANGED],
        "provided-required-arguments" => %w[FIELD_TYPE_CHANGED ARGUMENT_ADDED ARGUMENT_DEFAULT_VALUE_CHANGED ARGUMENT_TYPE_CHANGED DIRECTIVE_ARGUMENT_ADDED DIRECTIVE_ARGUMENT_TYPE_CHANGED DIRECTIVE_ARGUMENT_DEFAULT_VALUE_CHANGED DIRECTIVE_LOCATION_REMOVED],
        "variables-in-allowed-position" => %w[FIELD_TYPE_CHANGED ARGUMENT_TYPE_CHANGED INPUT_FIELD_TYPE_CHANGED DIRECTIVE_ARGUMENT_TYPE_CHANGED],
        "value-literals-of-correct-type" => %w[FIELD_TYPE_CHANGED TYPE_KIND_CHANGED ARGUMENT_TYPE_CHANGED INPUT_FIELD_ADDED INPUT_FIELD_TYPE_CHANGED INPUT_FIELD_REMOVED INPUT_FIELD_DEFAULT_VALUE_CHANGED ENUM_VALUE_REMOVED INPUT_OBJECT_ONE_OF_ADDED DIRECTIVE_ARGUMENT_TYPE_CHANGED],
        "one-of-input-objects" => %w[INPUT_OBJECT_ONE_OF_ADDED],
        "known-type-names" => %w[TYPE_REMOVED TYPE_KIND_CHANGED],
        "fragments-on-composite-type" => %w[TYPE_KIND_CHANGED],
        "variables-are-input-types" => %w[TYPE_REMOVED TYPE_KIND_CHANGED],
        "possible-fragment-spread" => %w[TYPE_REMOVED TYPE_KIND_CHANGED UNION_MEMBER_REMOVED IMPLEMENTED_INTERFACE_REMOVED ROOT_OPERATION_TYPE_CHANGED FIELD_TYPE_CHANGED],
        "known-directives" => %w[DIRECTIVE_REMOVED DIRECTIVE_LOCATION_REMOVED],
        "unique-directives-per-location" => %w[DIRECTIVE_REPEATABLE_REMOVED DIRECTIVE_REMOVED],
        "overlapping-fields-can-be-merged" => %w[FIELD_TYPE_CHANGED],
        "known-operation-types" => %w[ROOT_OPERATION_TYPE_REMOVED ROOT_OPERATION_TYPE_CHANGED]
      }.freeze
      # A field below one that returns another type can be another field, which takes other arguments.
      ARGUMENT_RULES = %w[known-argument-names provided-required-arguments variables-in-allowed-position value-literals-of-correct-type].freeze

      UNREAD = %w[core/syntax-error core/limited-input].freeze

      attr_reader :statistics, :broken, :diagnostics, :valid_before

      def initialize(set, old_schema, new_schema)
        @set = set
        @old, @new = old_schema, new_schema
        @diagnostics = set.diagnostics.map do |diagnostic|
          LintCore::Diagnostic.new(rule_id: diagnostic.rule_id, severity: :warning, message: diagnostic.message,
            location: diagnostic.location, related: diagnostic.related, operations: diagnostic.operations, data: diagnostic.data)
        end
        @broken = []
        @statistics = {count: set.operations.size, invalid_before: 0, invalid_before_operations: [],
          newly_valid: [], still_valid: 0, unverified: []}
      end

      def compare(changes)
        valid, invalidated = revalidate
        @valid_before = valid.size
        @matcher = Matcher.new(@old.index, @new.index, @set, valid)
        candidates = Hash.new { |hash, operation| hash[operation] = [] }
        changes.each do |change|
          matches = @matcher.matches(change)
          change.related_operations.concat(matches.map { |ref, confidence| operation_usage(ref, confidence) }.uniq)
          next unless invalidated.any?

          matches.each do |reference, confidence|
            if invalidated.key?(reference.operation)
              candidates[reference.operation] << [change, reference, confidence]
            end
          end
        end
        invalidated.each do |operation, (definition, errors)|
          attribute(operation, definition, errors, candidates[operation])
        end
      end

      def complete?
        # An expression in a JavaScript template can select fields that are not visible here.
        @statistics.fetch(:unverified).empty? && @set.units.none?(&:dynamic) &&
          @set.diagnostics.none? { |item| UNREAD.include?(item.rule_id) }
      end

      # Whether operations may use the changed element although no document shows it.
      def unseen?(change) = @set.adds?(change.coordinate)

      private

      def revalidate
        old_validator = LintCore::OperationValidator.new(@old)
        new_validator = LintCore::OperationValidator.new(@new)
        valid = Set.new
        invalidated = {}
        @set.units.each do |unit|
          next unless unit.operation

          name = unit.operation.display_name
          shared = @set.diagnostics_for(unit).reject { |item| item.rule_id == "core/limited-input" } # about another template
          before = old_validator.validate_unit(unit) + shared
          after = new_validator.validate_unit(unit) + shared
          warnings = (before + after).reject { |diagnostic| diagnostic.severity == :error }
          if warnings.any?
            @diagnostics.concat(warnings)
            @statistics[:unverified] << operation_entry(unit.operation)
          end

          if before.empty?
            valid.add(unit.operation)
            if after.empty?
              @statistics[:still_valid] += 1
            elsif warnings.empty?
              invalidated[name] = [unit.operation, after]
            end
          elsif before.any? { |diagnostic| diagnostic.severity == :error }
            @statistics[:invalid_before] += 1
            @statistics[:invalid_before_operations] << operation_entry(unit.operation).merge(errors: before.map(&:to_h))
            @statistics[:newly_valid] << operation_entry(unit.operation) if after.empty?
          end
        end
        [valid, invalidated]
      end

      def attribute(operation, definition, errors, candidates)
        attribution = errors.map do |error|
          ranked = candidates.filter_map do |change, reference, confidence|
            score = score_cause(error, change, reference)
            [score, change] if score
          end
          best = ranked.map(&:first).max
          ranked.select { |score, _| score == best }.map(&:last).uniq
        end
        causes = attribution.flatten.uniq
        entry = operation_entry(definition).merge(errors: errors.map(&:to_h),
          caused_by: causes.map { |change| {type: change.type, coordinate: change.coordinate, subject: change.subject}.compact },
          unattributed: attribution.any?(&:empty?))
        causes.each { |change| change.broken_operations << entry }
        @broken << entry.merge(causes: causes)
      end

      def score_cause(error, change, reference)
        rule = error.rule_id.delete_prefix("spec/")
        return unless CAUSES.fetch(rule, []).include?(change.type)
        # A stronger non-null guarantee is safe, but can conflict with the type of another field.
        return unless change.impacts.include?(:request) || rule == "overlapping-fields-can-be-merged"

        if change.type == "FIELD_TYPE_CHANGED"
          # A list of the same type, or one without null, has the same fields.
          same = change.old_value.delete("[]!") == change.new_value.delete("[]!")
          return if same && rule != "overlapping-fields-can-be-merged"
          return (1 if below?(error, reference)) if ARGUMENT_RULES.include?(rule)
        end

        extension = error.data.fetch(:extensions, {})
        type = extension["typeName"]
        if change.type == "FIELD_REMOVED" && type && change.coordinate != "#{type}.#{extension["fieldName"]}"
          return
        end
        if rule == "possible-fragment-spread" && change.type != "FIELD_TYPE_CHANGED"
          parent = extension["parentName"]
          return (5 if (change.type == "ROOT_OPERATION_TYPE_CHANGED") ? parent == change.new_value : @matcher.parted?(change, type, parent))
        end

        location = error.location
        # A new argument is no breaking change of a directive that operations can no longer use.
        return (1 if location == reference.location) if rule == "provided-required-arguments" && change.type == "DIRECTIVE_LOCATION_REMOVED"
        return 5 if location && [location, *error.related.map { |other| other[:location] }].include?(reference.location)
        return 4 if same_path?(error, reference, change)

        1 if change.type.start_with?("ROOT_OPERATION_TYPE_")
      end

      def same_path?(error, reference, change)
        error_path, reference_path = paths(error, reference)
        return false if error_path.size < 2 || error.location&.path != reference.location&.path

        error_path == reference_path.take(error_path.size) ||
          (change.type.match?(/\ADIRECTIVE_|_TYPE_CHANGED\z|_ONE_OF_ADDED\z/) && inside?(error, reference))
      end

      def inside?(error, reference)
        error_path, reference_path = paths(error, reference)
        reference_path.size > 1 && error.location&.path == reference.location&.path && reference_path == error_path.take(reference_path.size)
      end

      # Whether the error is in a field below the reference, and not in its own arguments or directives.
      def below?(error, reference)
        error_path, reference_path = paths(error, reference)
        name = error_path[reference_path.size]
        inside?(error, reference) && name && !name.start_with?("@") && reference.node.arguments.none? { |argument| argument.name == name }
      end

      # The path of an error starts at its fragment, and the path of a reference always at the operation.
      # Both are returned as the name of the fragment, if any, and the fields and arguments in it.
      def paths(error, reference)
        definition, *error_path = error.data[:path]&.map(&:to_s) # the items of a list are numbers
        error_path = error_path.reject { |name| name.match?(/\A\.\.\.(?: on |\z)/) }
        reference_path = reference.path.drop(1).map(&:to_s).grep_v(/\A@/)
        spread = reference_path.rindex { |name| name.start_with?("...") }
        fragment = reference_path[spread].delete_prefix("...") if spread
        [[definition.to_s[/\Afragment (.+)/, 1], *error_path], [fragment, *reference_path.drop(spread ? spread + 1 : 0)]]
      end

      def operation_entry(definition)
        {operation: definition.display_name, location: definition.location.to_h}
      end

      def operation_usage(reference, confidence)
        {operation: reference.operation, match: confidence, location: reference.location&.to_h,
          fragment_chain: reference.fragment_chain}
      end
    end

    class Matcher
      OperationUse = Data.define(:operation, :location, :fragment_chain, :path)
      GIVEN = %i[argument input_field directive_argument].freeze

      def initialize(old_index, new_index, set, valid)
        @old, @new = old_index, new_index
        @operations = valid.group_by(&:kind)
        @direct = Hash.new { |hash, key| hash[key] = [] }
        @returns = Hash.new { |hash, key| hash[key] = [] }
        @fields = Hash.new { |hash, key| hash[key] = [] }
        @variable_types = Hash.new { |hash, key| hash[key] = [] }
        @nested_inputs = {}
        @conditions = []
        @values = Hash.new { |hash, key| hash[key] = [] }
        return if valid.empty?

        LintCore::UsageIndex.new(old_index, set).references.each do |ref|
          next unless valid.include?(ref.operation_definition)

          @direct[ref.coordinate] << ref
          @conditions << ref if ref.via == :type_condition && ref.parent_type
          @values[ref.definition.type.named] << ref if GIVEN.include?(ref.kind)
          if ref.kind == :field
            @returns[ref.return_type] << ref
            @fields[owner(ref.coordinate)] << ref
          elsif ref.via == :variable_type
            nested_inputs(ref.coordinate).each { |name| @variable_types[name] << ref }
          end
        end
      end

      def matches(change)
        coordinate = change.coordinate || change.subject&.[](:target)
        matches = Catalog::ENTRIES.fetch(change.type).matches.flat_map do |rule|
          references(rule, change, coordinate)
        end
        matches.uniq.sort_by do |reference, confidence|
          [reference.operation, reference.location&.path.to_s, reference.location&.line.to_i,
            reference.location&.column.to_i, confidence]
        end
      end

      # Whether the change took away an object that two types had in common, and they have none now.
      def parted?(change, *types)
        case change.type
        when "UNION_MEMBER_REMOVED" then from, object = change.coordinate, change.old_value
        when "IMPLEMENTED_INTERFACE_REMOVED" then from, object = change.old_value, change.coordinate
        else object = change.coordinate
        end
        return false if from && !types.include?(from)

        (types.include?(object) || types.all? { |name| objects(@old, name).include?(object) }) &&
          types.map { |name| objects(@new, name) }.reduce(:&).empty?
      end

      private

      def objects(index, name)
        type = index.types[name]
        (type&.kind == :object) ? [name] : (type&.possible_types || [])
      end

      def references(rule, change, coordinate)
        case rule
        when :operation_kind
          @operations.fetch(change.operation_kind, []).map do |op|
            [OperationUse.new(operation: op.display_name, location: op.location, fragment_chain: [], path: []), "direct"]
          end
        when :field, :argument, :input_field, :enum_literal, :deprecation
          direct(@direct[coordinate])
        when :omitted_argument
          return [] if change.type == "ARGUMENT_ADDED" && !@new.find(coordinate)&.required?

          direct(omitted_argument(coordinate))
        when :omitted_required_argument
          return [] unless @new.find(coordinate)&.required? && !@old.find(coordinate)&.required?

          direct(omitted_argument(coordinate))
        when :directive
          return [] if change.type == "DIRECTIVE_ARGUMENT_ADDED" && (!@new.find(coordinate)&.required? || !@new.find(coordinate)&.owner&.executable?)

          direct(@direct[coordinate.split("(", 2).first])
        when :return_type
          returns(owner(coordinate))
        when :interface_return_type
          returns(change.old_value || change.new_value)
        when :given_value
          direct(@values[coordinate])
        when :impossible_spread
          direct(@conditions.select { |ref| parted?(change, ref.coordinate, ref.parent_type.name) })
        when :variable_type
          return [] if change.type == "INPUT_FIELD_ADDED" && !@new.find(coordinate)&.required?

          @variable_types[owner(coordinate)].map { |ref| [ref, "type_level"] }
        when :input_literal_type
          if change.type == "INPUT_FIELD_ADDED"
            return [] unless @new.find(coordinate)&.required?
          elsif change.type == "INPUT_FIELD_TYPE_CHANGED"
            return [] unless @new.find(coordinate)&.required? && !@old.find(coordinate)&.required?
          end
          refs = @direct[owner(coordinate)].select { |ref| ref.via == :literal }
          if change.type.start_with?("INPUT_FIELD_")
            field = coordinate.split(".", 2).last
            refs = refs.reject { |ref| ref.node.arguments.any? { |arg| arg.name == field } }
          end
          direct(refs)
        when :all_type_uses
          direct(@direct[coordinate].reject { |ref| ref.via == :variable_type } + @fields[coordinate]) +
            returns(coordinate) + @variable_types[coordinate].map { |ref| [ref, "type_level"] }
        when :applied_directive
          direct(@direct[coordinate]) + (coordinate == owner(coordinate) ? returns(coordinate) : [])
        else
          []
        end
      end

      def omitted_argument(coordinate)
        field, argument = coordinate.split("(", 2)
        name = argument.delete_suffix(":)")
        @direct[field].reject { |ref| ref.node.arguments.any? { |arg| arg.name == name } }
      end

      def owner(coordinate)
        coordinate&.split(".", 2)&.first
      end

      def nested_inputs(type)
        @nested_inputs[type] ||= begin
          pending = [type]
          reachable = Set.new
          until pending.empty?
            name = pending.pop
            next unless reachable.add?(name)

            fields = @old.types[name]&.input_fields
            pending.concat(fields.values.map { |field| field.type.named }) if fields
          end
          reachable
        end
      end

      def direct(references)
        references.map { |ref| [ref, "direct"] }
      end

      def returns(type)
        @returns[type].map { |ref| [ref, "return_type"] }
      end
    end
  end
end
