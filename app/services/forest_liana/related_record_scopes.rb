module ForestLiana
  # Empties a to-one related record that its own collection's scope hides, when the server flags
  # that scope as applying to related records. The root row is kept: a scope on users restricts
  # which users are seen, never which trees exist.
  #
  # Each related collection is checked with one query under its own scope, so values compare as
  # they do when listing that collection.
  module RelatedRecordScopes
    # includes names the relations the response serializes: one the getter left unloaded, such as
    # a relation whose scope reads the owner record, is loaded here rather than by the serializer.
    def self.redact(records, model, user, timezone, includes)
      associations = flagged_associations(model, user)
      return records if associations.empty?

      records = records.to_a
      served = includes.map(&:to_s)
      associations.each do |association|
        redact_association(records, association, user, timezone, served.include?(association.name.to_s))
      end

      records
    end

    # The SQL reading +column+ of the to-one record +association+ joins under +table+: null when
    # its collection's scope hides it, as it is served, so a search compares what the user sees.
    # +field+ is that column's name: see visible_condition.
    def self.read_column(association, table, column, user, timezone, field = nil)
      visible = visible_condition(association, table, user, timezone, field)
      visible ? "CASE WHEN #{visible} THEN #{column} END" : column
    end

    # The same for a sort, as the join it needs, or nil, and the column. MySQL refuses a subquery
    # in the ORDER BY of a DISTINCT list, which a has-many join makes, so there the records whose
    # related record is visible are joined as a derived table instead. It is keyed on the root table
    # alone: a count keeps the join but not the eager load that brings the related table in. The
    # derived table reads the whole root table, so other databases read the joined column directly.
    # With +foreign_key+, the column sorted is that foreign key on the root table, read as the
    # relation is served. +field+ is the name of the related column sorted: see visible_condition.
    def self.sort_column(association, table, column, user, timezone, foreign_key: nil, field: nil)
      return [nil, column] if association.nil? || association.polymorphic?

      model = association.active_record
      connection = model.connection
      unless connection.adapter_name.match?(/mysql|trilogy/i)
        return [nil, read_column(association, table, column, user, timezone, field)] unless foreign_key

        visible = foreign_key_condition(model, foreign_key, user, timezone)
        return [nil, visible ? "CASE WHEN #{visible} THEN #{column} END" : column]
      end

      # A belongs_to is read on the root's own foreign key: a join would alias a self-referential
      # table, and cannot take a scope that reads its owner.
      keyed = foreign_key_associations(model, association.foreign_key).any? { |candidate| candidate.name == association.name }
      visible = if foreign_key
                  foreign_key_condition(model, foreign_key, user, timezone)
                elsif keyed
                  key_condition(association, user, timezone, field)
                else
                  visible_condition(association, association.klass.table_name, user, timezone, field)
                end
      return [nil, column] unless visible

      root_keys = Array(model.primary_key)
      shown = keyed ? model.unscoped : model.unscoped.joins(association.name)
      shown = shown.where(visible).distinct.select(*root_keys.map { |key| model.arel_table[key] })
      # A foreign key the related record holds has its own derived table, beside the one its other
      # columns share, as a foreign key of the root does. Digested, since MySQL refuses an alias
      # over 64 characters.
      nested = field && foreign_key_associations(association.klass, field).any?
      own_table = nested || foreign_key
      suffix = own_table ? Digest::MD5.hexdigest([association.name, field, foreign_key].join('.')) : association.name
      derived = connection.quote_table_name("forest_visible_#{suffix}")
      root = connection.quote_table_name(model.table_name)
      keys = root_keys.map { |key| connection.quote_column_name(key) }
      on = keys.map { |key| "#{derived}.#{key} = #{root}.#{key}" }.join(' AND ')
      # An Arel node, not a string: Rails reads a string join's text for the tables it joins, and
      # would rename the eager-loaded related table this subquery names.
      join = Arel::Nodes::OuterJoin.new(
        Arel::Nodes::TableAlias.new(Arel::Nodes::Grouping.new(Arel.sql(shown.to_sql)), Arel.sql(derived)),
        Arel::Nodes::On.new(Arel.sql(on))
      )

      [join, "CASE WHEN #{derived}.#{keys.first} IS NOT NULL THEN #{column} END"]
    end

    # Whether the record +association+ joins under +table+ is one its collection's scope shows, or
    # nil when that scope does not apply to related records. Has-many records are never hidden.
    # When the column read, +field+, is a foreign key that record holds, the record it points at must
    # be shown too: the key reads as that relation is served.
    def self.visible_condition(association, table, user, timezone, field = nil)
      # With no primary key to match the record by, the key is tested on the joined row itself.
      if association && !association.polymorphic? && association.klass.primary_key.nil? && !scoped?(association, user)
        return field && foreign_key_condition(association.klass, field, user, timezone, table)
      end

      visible = visible_keys(association, user, timezone, field)
      return unless visible

      keys = Array(association.klass.primary_key)
      connection = association.klass.connection
      columns = keys.map { |key| "#{connection.quote_table_name(table)}.#{connection.quote_column_name(key)}" }
      "(#{columns.join(', ')}) IN (#{visible.to_sql})"
    end

    # The to-one relations of +model+ whose foreign key is the root column +column+: several may
    # share one. A key that is also the model's primary key identifies the root record itself, so it
    # stays as stored.
    def self.foreign_key_associations(model, column)
      return [] if Array(model.primary_key).map(&:to_s).include?(column.to_s)

      SchemaUtils.belongs_to_associations(model).select do |association|
        !association.polymorphic? && association.foreign_key.to_s == column.to_s &&
          Array(association.klass.primary_key).one? &&
          association.association_primary_key.to_s == association.klass.primary_key.to_s
      end
    end

    # Whether the record the root column +column+ points at is one its collection's scope shows, in
    # each collection it is a key of, or nil when +column+ is no such foreign key or no such scope
    # applies to related records. The foreign key then reads as empty for a hidden record, as the
    # relation is served.
    # A relation to a subclass that shares its key is tested on the records of that subclass only: the
    # others are served by the relations it shares the key with. +table+ is the name +model+ is
    # joined under.
    def self.foreign_key_condition(model, column, user, timezone, table = model.table_name)
      associations = foreign_key_associations(model, column)
      associations.filter_map do |association|
        condition = key_condition(association, user, timezone, table: table)
        klass = association.klass
        next condition if condition.nil? || associations.map(&:klass).uniq.one? || klass.descends_from_active_record?

        key = "#{model.connection.quote_table_name(table)}.#{model.connection.quote_column_name(column)}"
        "(#{condition} OR #{key} NOT IN (#{klass.unscoped.select(klass.primary_key).to_sql}))"
      end.uniq.join(' AND ').presence
    end

    # The same for a belongs_to +association+, read on the root's foreign key.
    def self.key_condition(association, user, timezone, field = nil, table: association.active_record.table_name)
      visible = visible_keys(association, user, timezone, field)
      return unless visible

      model = association.active_record
      "#{model.connection.quote_table_name(table)}.#{model.connection.quote_column_name(association.foreign_key)} IN (#{visible.to_sql})"
    end

    # The primary keys of the records the scope of +association+'s collection shows, or nil. With
    # +field+ a foreign key they hold, only of those whose key is empty or points at a shown record.
    def self.visible_keys(association, user, timezone, field = nil)
      return if user.nil? || association.nil? || association.polymorphic?

      klass = association.klass
      name = ForestLiana.name_for(klass)
      scoped = scoped?(association, user)
      key_shown = field && foreign_key_condition(klass, field, user, timezone)
      return unless scoped || key_shown

      in_scope = scoped ? ScopeManager.apply_scopes_on_records(klass.unscoped, user, name, timezone) : klass.unscoped
      if key_shown
        key = "#{klass.quoted_table_name}.#{klass.connection.quote_column_name(field)}"
        in_scope = in_scope.where("#{key_shown} OR #{key} IS NULL")
      end
      # A scope going through a relation eager loads it, which would select every column.
      joined = in_scope.eager_load_values + in_scope.includes_values
      in_scope = in_scope.except(:eager_load, :includes, :preload).left_outer_joins(joined) if joined.any?
      in_scope.select(*Array(klass.primary_key).map { |key| klass.arel_table[key] })
    end

    # Whether the scope of +association+'s collection hides its records. Has-many records never are.
    def self.scoped?(association, user)
      !user.nil? && !association.collection? && ScopeManager.applies_to_related_records?(ForestLiana.name_for(association.klass), user)
    end

    # The validated list the serializer walks: a relation whose model cannot be resolved is left out.
    # A polymorphic relation is kept whenever one of its targets may be flagged: each target class
    # is checked on its own once the records are loaded.
    def self.flagged_associations(model, user)
      SchemaUtils.one_associations(model).select do |association|
        if association.polymorphic?
          true
        else
          ScopeManager.applies_to_related_records?(ForestLiana.name_for(association.klass), user)
        end
      end
    end

    def self.redact_association(records, association, user, timezone, served)
      relations = records.compact.map { |record| record.association(association.name) }
      # An owner whose select left out its key cannot load the relation, and the serializer
      # resolves it to null: only loadable relations are loaded here. A has_one :through is keyed
      # on the owner through its first hop.
      owner_reflection = association.is_a?(ActiveRecord::Reflection::ThroughReflection) ? association.through_reflection : association
      owner_keys = Array(owner_reflection.join_foreign_key).map(&:to_s)
      owner_keys << association.foreign_type.to_s if association.polymorphic?
      if served
        relations.each do |related|
          related.load_target if owner_keys.all? { |key| related.owner.has_attribute?(key) }
        end
      end
      loaded = relations.select { |related| related.loaded? && related.target }
      return if loaded.empty?

      loaded.group_by { |related| association.polymorphic? ? related.klass : association.klass }.each do |klass, targets|
        next if association.polymorphic? &&
                !ScopeManager.applies_to_related_records?(ForestLiana.name_for(klass), user)

        redact_targets(targets, klass, user, timezone)
      end
    end

    def self.redact_targets(loaded, klass, user, timezone)
      keys = Array(klass.primary_key)
      key_of = ->(record) { keys.map { |key| record[key] } }
      ids = loaded.map { |related| key_of.call(related.target) }.uniq
      condition = keys.one? ? { keys.first => ids.map(&:first) } : { keys => ids }
      in_scope = ScopeManager.apply_scopes_on_records(
        klass.unscoped.where(condition), user, ForestLiana.name_for(klass), timezone
      )
      visible = in_scope.pluck(*keys.map { |key| klass.arel_table[key] }).map { |row| Array(row) }.to_set

      loaded.each do |related|
        next if visible.include?(key_of.call(related.target))

        related.target = nil
        # A listed page's polymorphic preload defines a reader returning the target it loaded,
        # which the serializer would read past the emptied association.
        name = related.reflection.name
        related.owner.singleton_class.send(:remove_method, name) if related.owner.singleton_methods(false).include?(name)
      end
    end

    private_class_method :visible_keys, :scoped?, :key_condition, :flagged_associations, :redact_association, :redact_targets
  end
end
