module ForestLiana
  class FiltersParser
    AGGREGATOR_OPERATOR = %w(and or).freeze

    # Populated by apply_filters, read by callers that need to know which associations a filter
    # actually joined — e.g. to keep their columns in a narrowed SELECT alongside the JOIN a
    # filter condition already forces regardless of what the caller itself would have joined.
    attr_reader :joins

    # The `field` of every leaf in a filter tree, however deeply nested — the same tree
    # `apply_filters` will walk, read rather than re-derived. A non-Hash node (a top-level
    # `filters=[]`, say) is left out rather than crashing on `node['aggregator']`: it still reaches
    # `ensure_valid_aggregation`'s own 422 once `apply_filters` runs. A leaf with no valid `field`
    # is likewise left out: `ensure_valid_condition` raises its own 422 for it right after this is
    # read, and a non-String value would otherwise reach FieldPath, which expects one.
    def self.field_paths(filter)
      return [] unless filter.is_a?(Hash)
      if filter['aggregator']
        return [] unless filter['conditions'].is_a?(Array)
        return filter['conditions'].flat_map { |condition| field_paths(condition) }
      end

      filter['field'].is_a?(String) ? [filter['field']] : []
    end

    # +user+ is given for a caller's filter only: a related record its collection's scope hides
    # then reads as empty. A scope's own filter is parsed without it and keeps its meaning.
    def initialize(filters, resource, timezone, params = nil, user: nil)
      @filters = filters
      @params = params
      @resource = resource
      @timezone = timezone
      @user = user
      @operator_date_parser = OperatorDateIntervalParser.new(timezone)
      @joins = []
    end

    def apply_filters
      return @resource unless @filters

      where_clause = parse_aggregation(@filters)
      return @resource unless where_clause

      @joins.each do |join|
        @resource = @resource.eager_load(join.name)
      end

      @resource.where(where_clause)
    end

    def parse_aggregation(node)
      ensure_valid_aggregation(node)

      return parse_condition(node) unless node['aggregator']

      conditions = []
      node['conditions'].each do |condition|
        conditions.push(parse_aggregation(condition))
      end

      operator = parse_aggregation_operator(node['aggregator'])

      conditions.empty? ? nil : "(#{conditions.join(" #{operator} ")})"
    end

    def parse_condition(condition)
      where = parse_condition_without_smart_field(condition)

      field_name = condition['field']

      if ForestLiana::SchemaHelper.is_smart_field?(@resource, field_name)
        schema = ForestLiana.schema_for_resource(@resource)
        field_schema = schema.fields.find do |field|
          field[:field].to_s == field_name
        end

        unless field_schema.try(:[], :filter)
          raise ForestLiana::Errors::NotImplementedMethodError.new("method filter on smart field '#{field_name}' not found")
        end

        return field_schema[:filter].call(condition, where)
      end

      where
    end

    def get_association_field_and_resource(field_name)
      if is_belongs_to(field_name)
        association = field_name.partition(':').first.to_sym
        association_field = field_name.partition(':').last

        unless @resource.reflect_on_association(association)
          raise ForestLiana::Errors::HTTP422Error.new("Association '#{association}' not found")
        end

        current_resource = @resource.reflect_on_association(association).klass

        return association_field, current_resource
      else
        return field_name, @resource
      end
    end

    def parse_condition_without_smart_field(condition)
      ensure_valid_condition(condition)

      operator = condition['operator']
      value = condition['value']
      field_name = condition['field']

      # NOTICE: captured before the enum mapping below, which turns an unknown
      #         enum value into nil and would otherwise look like a null filter.
      null_value = value.nil?

      if @operator_date_parser.is_date_operator?(operator)
        field_schema = SchemaUtils.find_column_schema_by_name(ForestLiana.name_for(@resource), field_name)
        condition = @operator_date_parser.get_date_filter(operator, value, field_schema)
        return condition_on(field_name) { |field| "#{field} #{condition}" }
      end

      association_field, current_resource = get_association_field_and_resource(field_name)

      # NOTICE: Set the integer value instead of a string if "enum" type
      # NOTICE: Rails 3 do not have a defined_enums method
      if current_resource.respond_to?(:defined_enums) && current_resource.defined_enums.has_key?(association_field)
        value = map_enum_value(current_resource.defined_enums[association_field], operator, value)
      end

      case_insensitive = operator == 'i_contains'

      # NOTICE: the UI sends a null equality filter as a JSON null; `= NULL` and
      #         `!= NULL` never match anything in SQL.
      if null_value
        return condition_on(field_name) { |field| "#{field} IS NULL" } if operator == 'equal'
        return condition_on(field_name) { |field| "#{field} IS NOT NULL" } if operator == 'not_equal'
      end

      condition_on(field_name, case_insensitive) do |field|
        sanitize_condition("#{field} #{parse_operator(operator)}", operator, parse_value(operator, value))
      end
    end

    # The condition the block builds on +field+'s SQL. A related record its collection's scope
    # hides meets it as an empty field would, as it is served. The test sits beside the comparison
    # rather than around the column, so the column keeps its type: SQLite would drop it.
    def condition_on(field, insensitive = false)
      condition = yield parse_field_name(field, insensitive)
      visible = related_visible_condition(field)
      visible ? "CASE WHEN #{visible} THEN #{condition} ELSE #{yield 'NULL'} END" : condition
    end

    def parse_aggregation_operator(aggregator_operator)
      unless AGGREGATOR_OPERATOR.include?(aggregator_operator)
        raise_unknown_operator_error(aggregator_operator)
      end

      aggregator_operator.upcase
    end

    def parse_operator(operator)
      case operator
      when 'not'
        'NOT'
      when 'greater_than', 'after'
        '>'
      when 'less_than', 'before'
        '<'
      when 'contains', 'starts_with', 'ends_with', 'i_contains'
        'LIKE'
      when 'not_contains'
        'NOT LIKE'
      when 'not_equal'
        '!='
      when 'equal'
        '='
      when 'blank'
        'IS'
      when 'present'
        'IS NOT'
      when 'in'
        'IN'
      else
        raise_unknown_operator_error(operator)
      end
    end

    def parse_value(operator, value)
      case operator
      when 'not', 'greater_than', 'less_than', 'not_equal', 'equal', 'before', 'after'
        value
      when 'contains', 'not_contains'
        "%#{value}%"
      when 'i_contains'
        "%#{value.downcase}%"
      when 'starts_with'
        "#{value}%"
      when 'ends_with'
        "%#{value}"
      when 'in'
        if value.kind_of?(String)
          value.split(',').map { |val| val.strip() }
        else
          value
        end
      when 'present', 'blank'
      else
        raise_unknown_operator_error(operator)
      end
    end

    def parse_field_name(field, insensitive = false)
      if is_belongs_to(field)
        current_resource = @resource.reflect_on_association(field.split(':').first.to_sym)&.klass
        raise ForestLiana::Errors::HTTP422Error.new("Field '#{field}' not found") unless current_resource

        get_association_name_for_condition(field)
        quoted_table_name = current_resource.table_name
        field_name = field.split(':')[1]
      else
        quoted_table_name = @resource.quoted_table_name
        current_resource = @resource
        field_name = field
      end
      quoted_field_name = ActiveRecord::Base.connection.quote_column_name(field_name)

      column_found = current_resource.columns.find { |column| column.name == field.split(':').last }
      if column_found.nil? && !ForestLiana::SchemaHelper.is_smart_field?(current_resource, field_name)
        raise ForestLiana::Errors::HTTP422Error.new("Field '#{field}' not found")
      end

      insensitive ? "LOWER(#{quoted_table_name}.#{quoted_field_name})" : "#{quoted_table_name}.#{quoted_field_name}"
    end

    # A column that is a relation's foreign key reads as that relation is served, on the root and
    # on a related record.
    def related_visible_condition(field)
      # Built once per field: each condition on it would otherwise rebuild the scope's subquery.
      @visible_conditions ||= {}
      return @visible_conditions[field] if @visible_conditions.key?(field)

      @visible_conditions[field] =
        if is_belongs_to(field)
          relation, column = field.split(':')
          association = @resource.reflect_on_association(relation.to_sym)
          RelatedRecordScopes.visible_condition(association, association.klass.table_name, @user, @timezone, column)
        else
          RelatedRecordScopes.foreign_key_condition(@resource, field, @user, @timezone)
        end
    end

    def is_belongs_to(field)
      field.include?(':')
    end

    def get_association_name_for_condition(field)
      field, subfield = field.split(':')

      association = @resource.reflect_on_association(field.to_sym)
      return nil if association.blank?

      @joins << association unless @joins.include? association

      association.name
    end

    # NOTICE: Look for a previous interval condition matching the following:
    #         - If the filter is a simple condition at the root the check is done right away.
    #         - There can't be a previous interval condition if the aggregator is 'or' (no meaning).
    #         - The condition's operator has to be elligible for a previous interval.
    #         - There can't be two previous interval condition.
    def get_previous_interval_condition
      return if @filters.blank?

      current_previous_interval = nil
      # NOTICE: Leaf condition at root
      unless @filters['aggregator']
        return @filters if @operator_date_parser.has_previous_interval?(@filters['operator'])
      end

      if @filters['aggregator'] === 'and'
        @filters['conditions'].each do |condition|
          # NOTICE: Nested conditions
          return nil if condition['aggregator']

          if @operator_date_parser.has_previous_interval?(condition['operator'])
            # NOTICE: There can't be two previous_interval.
            return nil if current_previous_interval

            current_previous_interval = condition
          end
        end
      end

      current_previous_interval
    end

    def apply_filters_on_previous_interval(previous_condition)
      # Ressource should have already been joined
      where = parse_aggregation_on_previous_interval(@filters, previous_condition)

      @resource.where(where)
    end

    def parse_aggregation_on_previous_interval(node, previous_condition)
      raise_empty_condition_in_filter_error unless node

      return parse_previous_interval_condition(node) unless node['aggregator']

      conditions = []
      node['conditions'].each do |condition|
        if condition == previous_condition
          conditions.push(parse_previous_interval_condition(condition))
        else
          conditions.push(parse_aggregation(condition))
        end
      end

      operator = parse_aggregation_operator(node['aggregator'])

      conditions.empty? ? nil : "(#{conditions.join(" #{operator} ")})"
    end

    def parse_previous_interval_condition(condition)
      raise_empty_condition_in_filter_error unless condition
      field_schema = SchemaUtils.find_column_schema_by_name(ForestLiana.name_for(@resource), condition['field'])

      parsed_condition = @operator_date_parser.get_date_filter_for_previous_interval(
        condition['operator'],
        condition['value'],
        field_schema
      )

      condition_on(condition['field']) { |field| "#{field} #{parsed_condition}" }
    end

    def raise_unknown_operator_error(operator)
      raise ForestLiana::Errors::HTTP422Error.new("Unknown provided operator '#{operator}'")
    end

    def raise_empty_condition_in_filter_error
      raise ForestLiana::Errors::HTTP422Error.new('Empty condition in filter')
    end

    def ensure_valid_aggregation(node)
      raise ForestLiana::Errors::HTTP422Error.new('Filters cannot be a raw value') unless node.is_a?(Hash)
      raise_empty_condition_in_filter_error if node.empty?
      # A Hash `conditions` degrades into this same error by accident, via Hash#each yielding
      # [key, value] pairs one level down — every other non-Array shape (nil in particular)
      # would otherwise crash uncaught instead of answering this 422.
      if node['aggregator'] && !node['conditions'].is_a?(Array)
        raise ForestLiana::Errors::HTTP422Error.new('Filters cannot be a raw value')
      end
    end

    def ensure_valid_condition(condition)
      raise_empty_condition_in_filter_error if condition.empty?
      raise ForestLiana::Errors::HTTP422Error.new('Condition cannot be a raw value') unless condition.is_a?(Hash)
      unless condition['field'].is_a?(String) and condition['operator'].is_a?(String)
        raise ForestLiana::Errors::HTTP422Error.new('Invalid condition format')
      end
    end

    private

    # NOTICE: `in` carries several values, so each one has to be mapped on its own. Mapping the
    #         whole payload would look up "king,villager" in the enum, find nothing and produce
    #         an `IN (NULL)` matching no row at all.
    def map_enum_value(enums, operator, value)
      return enums[value] unless operator == 'in'

      values = value.is_a?(String) ? value.split(',').map(&:strip) : Array(value)
      values.map { |item| enums[item] }
    end

    def prepare_value_for_operator(operator, value)
      # parenthesis around the parsed_value are required to make the `IN` operator work
      operator == 'in' ? "(#{value})" : value
    end

    def sanitize_condition(field_and_operator, operator, parsed_value)
      if Rails::VERSION::MAJOR < 5
        condition_value = prepare_value_for_operator(operator, ActiveRecord::Base.sanitize(parsed_value))
        "#{field_and_operator} #{condition_value}"
        # NOTICE: sanitize method as been removed in Rails 5.1 and sanitize_sql introduced in Rails 5.2.
      elsif Rails::VERSION::MAJOR == 5 && Rails::VERSION::MINOR == 1
        condition_value = prepare_value_for_operator(operator, ActiveRecord::Base.connection.quote(parsed_value))
        "#{field_and_operator} #{condition_value}"
      else
        condition_value = prepare_value_for_operator(operator, '?')
        ActiveRecord::Base.sanitize_sql(["#{field_and_operator} #{condition_value}", parsed_value])
      end
    end
  end
end
