require 'yaml'
require 'date'
require 'bigdecimal'
require_relative 'model_yaml_dialects'

module Cosmosys
  # Explicit, bounded draft. No selector, database lookup, callbacks or writes.
  class ModelYamlDocument
    class Invalid < ArgumentError; end
    MAX_BYTES = 1_048_576
    MAX_ITEMS = 500
    MAX_RELATIONS = 2000
    attr_reader :data, :dialect
    ROOT_KEYS = %w[format version project_profile projects items relations diagram].freeze
    ITEM_KEYS = %w[type project parent csid subject description position source_id boundary chapter closed done_ratio due_date assigned_to_id fields].freeze

    def initialize(text, expected_profile: nil, allow_empty: false)
      raise Invalid, message(:size) if text.to_s.bytesize > MAX_BYTES
      syntax = Psych.parse(text.to_s)
      validate_syntax!(syntax, 0) if syntax
      @data = YAML.safe_load(text.to_s, permitted_classes: [], permitted_symbols: [], aliases: false)
      mapping!(data, 'document', ROOT_KEYS)
      raise Invalid, message(:format) unless data['format'] == 'cosmosys-model' && data['version'] == 1
      profile = data['project_profile']
      raise Invalid, message(:unknown_profile) unless profile.is_a?(String) && ProjectProfileRegistry.registered?(profile)
      raise Invalid, message(:profile_mismatch, profile: profile, expected_profile: expected_profile) if expected_profile && profile != expected_profile
      @dialect = ModelYamlDialects.fetch(profile)
      validate_projects!
      validate_items!(allow_empty: allow_empty)
      validate_relations!
      validate_diagram!
    rescue Psych::SyntaxError => error
      raise Invalid, message(:malformed_yaml, line: error.line, column: error.column)
    rescue Psych::Exception
      raise Invalid, message(:unsupported_yaml)
    rescue TypeError, KeyError, ArgumentError => error
      raise Invalid, error.message
    end

    def profile = data.fetch('project_profile')
    def projects = data.fetch('projects')
    def items = data.fetch('items')
    def relations = data.fetch('relations', [])

    private

    def message(key, **variables)
      I18n.t(key, scope: 'cosmosys.model_yaml.validation', **variables)
    end

    def mapping!(value, location, allowed = nil)
      raise Invalid, message(:mapping, location: location) unless value.is_a?(Hash) && value.keys.all? { |key| key.is_a?(String) }
      unknown = value.keys - allowed if allowed
      raise Invalid, message(:unknown_fields, location: location, fields: unknown.join(', ')) if unknown&.any?
    end

    def validate_syntax!(node, depth)
      raise Invalid, message(:depth) if depth > 64
      if node.is_a?(Psych::Nodes::Mapping)
        keys = node.children.each_slice(2).map(&:first)
        raise Invalid, message(:complex_keys) unless keys.all? { |key| key.is_a?(Psych::Nodes::Scalar) }
        values = keys.map(&:value)
        raise Invalid, message(:duplicate_keys) unless values.uniq.size == values.size
        raise Invalid, message(:merge_keys) if values.include?('<<')
      end
      Array(node.children).each { |child| validate_syntax!(child, depth + 1) }
    end

    def validate_projects!
      mapping!(projects, 'projects')
      raise Invalid, message(:project_count) unless projects.size.between?(1, 50)
      projects.each do |key, row|
        identifier!(key)
        mapping!(row, "project #{key}", %w[name cscode parent])
        raise Invalid, message(:project_name, key: key) unless row['name'].is_a?(String) && !row['name'].strip.empty?
        raise Invalid, message(:project_code, key: key) if row.key?('cscode') && !(row['cscode'].is_a?(String) && row['cscode'].match?(/\A[a-zA-Z0-9]+\z/))
        raise Invalid, message(:project_parent, key: key) if row.key?('parent') && !projects.key?(row['parent'])
      end
      no_cycles!(projects, 'project')
    end

    def validate_items!(allow_empty:)
      mapping!(items, 'items')
      minimum = allow_empty ? 0 : 1
      raise Invalid, message(:item_count, minimum: minimum, maximum: MAX_ITEMS) unless items.size.between?(minimum, MAX_ITEMS)
      source_ids = []; csids = []
      items.each do |key, row|
        identifier!(key)
        mapping!(row, "item #{key}", ITEM_KEYS)
        kind = dialect.types[row['type']]
        raise Invalid, message(:unknown_type, key: key, type: row['type'].inspect) unless kind && ItemKindRegistry.registered?(kind)
        raise Invalid, message(:unknown_project, key: key) unless projects.key?(row['project'])
        raise Invalid, message(:subject, key: key) unless row['subject'].is_a?(String) && !row['subject'].strip.empty?
        raise Invalid, message(:description, key: key) if row.key?('description') && !row['description'].is_a?(String)
        raise Invalid, message(:item_parent, key: key) if row.key?('parent') && !items.key?(row['parent'])
        %w[closed boundary].each { |field| raise Invalid, message(:boolean_field, key: key, field: field) if row.key?(field) && ![true, false].include?(row[field]) }
        %w[source_id position assigned_to_id].each do |field|
          next unless row.key?(field)
          raise Invalid, message(:integer_field, key: key, field: field) unless row[field].is_a?(Integer) && row[field].between?(1, 2_147_483_647)
        end
        raise Invalid, message(:done_ratio, key: key) if row.key?('done_ratio') && !(row['done_ratio'].is_a?(Integer) && row['done_ratio'].between?(0, 100))
        if row.key?('due_date')
          raise Invalid, message(:due_date, key: key) unless row['due_date'].is_a?(String) && row['due_date'].match?(/\A\d{4}-\d{2}-\d{2}\z/)
          begin
            Date.iso8601(row['due_date'])
          rescue Date::Error
            raise Invalid, message(:invalid_date, key: key)
          end
        end
        %w[csid chapter].each { |field| raise Invalid, message(:text_field, key: key, field: field) if row.key?(field) && !row[field].is_a?(String) }
        csids << row['csid'].downcase if row['csid']
        source_ids << row['source_id'] if row['source_id']
        mapping!(row.fetch('fields', {}), "item #{key} fields", dialect.fields.keys)
        targets = []
        row.fetch('fields', {}).each do |field, value|
          target = dialect.fields.fetch(field)
          raise Invalid, message(:duplicate_alias, key: key, target: target) if targets.include?(target)
          targets << target
          unless value.nil? || [true, false].include?(value) || value.is_a?(String) || value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)
            raise Invalid, message(:scalar_field, key: key, field: field)
          end
          attribute = Issue.attribute_types[target]
          if %i[decimal float integer].include?(attribute&.type) && !value.nil?
            number = BigDecimal(value.to_s, exception: false)
            raise Invalid, message(:bounded_number, key: key, field: field) unless number&.finite? && number.abs < BigDecimal('1e100')
          end
        end
        dialect.validate_item&.call(row)
      end
      raise Invalid, message(:duplicate_csid) unless csids.uniq.size == csids.size
      raise Invalid, message(:duplicate_source) unless source_ids.uniq.size == source_ids.size
      no_cycles!(items, 'item')
      items.each do |key, row|
        next unless row['parent']
        parent = items.fetch(row['parent'])
        kind = ItemKindRegistry.fetch(dialect.types.fetch(row['type']))
        parent_kind = ItemKindRegistry.fetch(dialect.types.fetch(parent['type']))
        unless parent_kind.can_have_children != false && (kind.allowed_parent_profiles.nil? || kind.allowed_parent_profiles.include?(parent_kind.key)) &&
               (parent_kind.allowed_child_profiles.nil? || parent_kind.allowed_child_profiles.include?(kind.key))
          raise Invalid, message(:invalid_hierarchy, key: key)
        end
      end
    end

    def validate_relations!
      raise Invalid, message(:relation_count, maximum: MAX_RELATIONS) unless relations.is_a?(Array) && relations.size <= MAX_RELATIONS
      seen = []
      relations.each do |row|
        mapping!(row, 'relation', %w[from to type delay])
        raise Invalid, message(:relation_endpoints) unless items.key?(row['from']) && items.key?(row['to'])
        raise Invalid, message(:relation_type) unless %w[blocks precedes relates].include?(row['type'])
        raise Invalid, message(:self_relation) if row['from'] == row['to']
        raise Invalid, message(:relation_delay) if row.key?('delay') && !row['delay'].is_a?(Integer)
        identity = row.values_at('from', 'to', 'type')
        raise Invalid, message(:duplicate_relation) if seen.include?(identity)
        seen << identity
        dialect.validate_relation&.call(row, items)
      end
    end

    def validate_diagram!
      options = data.fetch('diagram', {})
      mapping!(options, 'diagram', %w[rankdir layout container_policy focus])
      raise Invalid, message(:focus) if options.key?('focus') && !items.key?(options['focus'])
      raise Invalid, message(:rankdir) if options['rankdir'] && !%w[TB LR].include?(options['rankdir'])
      raise Invalid, message(:layout) if options['layout'] && options['layout'] != 'dot'
      if options['container_policy'] && !%w[all_containers related_only].include?(options['container_policy'])
        raise Invalid, message(:container_policy)
      end
    end

    def no_cycles!(rows, label)
      rows.each_key do |key|
        seen = []; current = key
        while current
          raise Invalid, message(:cyclic_hierarchy, label: label) if seen.include?(current) || seen.size >= 64
          seen << current
          current = rows.fetch(current)['parent']
        end
      end
    end

    def identifier!(key)
      raise Invalid, message(:invalid_identifier, identifier: key.inspect) unless key.match?(/\A[a-zA-Z0-9_][a-zA-Z0-9_.-]*\z/) && key.length <= 128
    end
  end
end
