module ForestLiana
  class PieStatGetter < StatGetter
    include AggregationHelper
    attr_accessor :record

    def perform
      if @params[:groupByFieldName]
        timezone_offset = @params[:timezone].to_i
        [@params[:groupByFieldName], @params[:aggregateFieldName]].compact_blank.each { |field| FieldPath.assert_column!(@resource, field) }
        resource = optimize_record_loading(@resource, get_resource)

        resource = filter_parser_for(resource).apply_filters

        # A row whose related record is hidden, or the record a foreign key it holds points at, is
        # left out rather than grouped as empty.
        [@params[:groupByFieldName], @params[:aggregateFieldName]].grep(/:/).each do |field|
          relation, column = field.split(':')
          association = @resource.reflect_on_association(relation.to_sym)
          table = association&.table_name
          visible = RelatedRecordScopes.visible_condition(association, table, @user, @params[:timezone], column)
          next unless visible

          connection = association.klass.connection
          # With no primary key, only the key the related record holds was tested.
          key = "#{connection.quote_table_name(table)}.#{connection.quote_column_name(Array(association.klass.primary_key).first || column)}"
          resource = resource.where("#{visible} OR #{key} IS NULL")
        end
        # The same for a relation's foreign key, read on the root table.
        [@params[:groupByFieldName], @params[:aggregateFieldName]].compact.grep_v(/:/).each do |field|
          visible = RelatedRecordScopes.foreign_key_condition(@resource, field, @user, @params[:timezone])
          next unless visible

          key = "#{@resource.quoted_table_name}.#{@resource.connection.quote_column_name(field)}"
          resource = resource.where("#{visible} OR #{key} IS NULL")
        end

        aggregation_type = @params[:aggregator].downcase
        aggregation_field = @params[:aggregateFieldName]
        alias_name = aggregation_alias(aggregation_type, aggregation_field)

        resource = resource
                     .group(groupByFieldName)
                     .order(Arel.sql("#{alias_name} DESC"))
                     .pluck(groupByFieldName, Arel.sql("#{aggregation_sql(aggregation_type, aggregation_field)} AS #{alias_name}"))

        result = resource.map do |key, value|
            # NOTICE: Display the enum name instead of an integer if it is an
            #         "Enum" field type on old Rails version (before Rails
            #         5.1.3).
            if @resource.respond_to?(:defined_enums) &&
              @resource.defined_enums.has_key?(@params[:groupByFieldName]) &&
              key.is_a?(Integer)
              key = @resource.defined_enums[@params[:groupByFieldName]].invert[key]
            elsif @resource.columns_hash[@params[:groupByFieldName]] &&
              @resource.columns_hash[@params[:groupByFieldName]].type == :datetime
              # NOTICE: A nil datetime group key would raise NoMethodError on
              #         `nil + timezone_offset.hours`; label it explicitly.
              key = key.present? ? (key + timezone_offset.hours).strftime('%d/%m/%Y %T') : 'No value'
            end

            { key: key, value: value }
          end

        @record = Model::Stat.new(value: result)
      end
    end

    def groupByFieldName
      resolve_field_path(@params[:groupByFieldName])
    end
  end
end
