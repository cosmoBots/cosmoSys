require 'date'
require 'digest'
require 'json'
require 'securerandom'
require 'stringio'
require 'tempfile'

module Cosmosys
  class OdsImportService
    FORMAT_VERSION = OdsExportService::FORMAT_VERSION
    MAX_ROWS = 10_000
    EMPTY_ROW_LIMIT = 10
    TECHNICAL_HEADERS = %w[row_uuid base_signature base_values].freeze
    ITEM_ID_HEADERS = %w[csid source_id].freeze
    ITEM_FIELDS = %w[
      project subject description tracker status parent blocking_items precedent_items
      related_items done_ratio estimated_hours assignee priority version category start_date due_date
    ].freeze
    DOCUMENT_FIELDS = %w[project title category external_code document_date document_version description].freeze
    CATALOG_FIELDS = %w[item family document sense location markdown_reference].freeze

    class ImportError < StandardError
      attr_reader :context

      def initialize(message, context = {})
        super(message)
        @context = context
      end
    end

    attr_reader :transfer, :project, :user

    def initialize(transfer, user: transfer.user, progress: nil)
      @transfer = transfer
      @project = transfer.project
      @user = user
      @progress = progress
    end

    def analyse!
      return transfer if transfer.reload.superseded?

      clear_events!
      transfer.update!(state: 'analysing')
      report_progress(5, 'loading_workbook')
      workbook_data = read_workbook
      report_progress(30, 'validating')
      validate_manifest!(workbook_data.fetch('manifest'))
      report_progress(45, 'digesting')
      payload_sha256 = semantic_digest(workbook_data)
      transfer.update!(payload_sha256: payload_sha256, export_id: workbook_data.dig('manifest', 'export_id'), format_version: workbook_data.dig('manifest', 'format_version'))
      duplicate = Cosmosys::OdsTransfer.where(project_id: project.id, direction: 'import', state: 'applied', payload_sha256: payload_sha256).where.not(id: transfer.id).exists?
      event!('error', 'duplicate_payload', message: I18n.t(:error_cosmosys_ods_duplicate_payload)) if duplicate

      report_progress(60, 'planning')
      plan = build_plan(workbook_data)
      report_progress(95, 'finalizing_analysis')
      blocking = transfer.events.where(severity: 'error').exists?
      transfer.with_lock do
        return transfer if transfer.superseded?

        transfer.summary = plan.merge('blocking' => blocking, 'payload_sha256' => payload_sha256, 'progress' => 100,
                                      'progress_phase' => blocking ? 'rejected' : 'awaiting_confirmation')
        transfer.state = blocking ? 'rejected' : 'awaiting_confirmation'
        transfer.save!
      end
      transfer
    rescue StandardError => error
      return transfer if transfer.reload.superseded?

      context = error.respond_to?(:context) ? error.context : {}
      event!('error', 'analysis_failed', context.merge(message: error.message)) unless transfer.events.where(code: 'analysis_failed').exists?
      transfer.update!(state: 'failed', summary: transfer.summary.merge('blocking' => true, 'exception' => error.class.name,
                                                                        'row_errors' => localized_error_summary,
                                                                        'progress_phase' => 'failed'))
      transfer
    end

    def apply!
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_awaiting) unless transfer.applicable? || transfer.state == 'applying'
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_superseded) if transfer.superseded_by_newer_import?
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_cannot_edit) unless user.allowed_to?(:edit_project, project)

      transfer.update!(state: 'applying')
      report_progress(5, 'verifying_upload')
      current_data = read_workbook
      current_digest = semantic_digest(current_data)
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_workbook_changed) unless current_digest == transfer.payload_sha256

      result = { 'created_items' => 0, 'updated_items' => 0, 'created_documents' => 0, 'updated_documents' => 0, 'created_catalog_refs' => 0, 'updated_catalog_refs' => 0 }
      resolved_items = {}
      resolved_documents = {}
      provisional_markers = {}

      ActiveRecord::Base.transaction do
        Cosmosys::SiblingOrder.without_normalization do
          report_progress(15, 'applying_items')
          apply_items!(current_data.fetch('items'), current_data.fetch('extra'), resolved_items, result)
          report_progress(45, 'applying_hierarchy')
          apply_item_hierarchy_and_relations!(current_data.fetch('items'), current_data.fetch('extra'), resolved_items)
        end
        report_progress(60, 'applying_documents')
        apply_documents!(current_data.fetch('documents'), resolved_documents, result)
        report_progress(72, 'applying_catalog')
        apply_catalog!(current_data.fetch('catalog'), resolved_items, resolved_documents, provisional_markers, result)
        report_progress(82, 'reconciling_references')
        replace_provisional_markers!(resolved_items.values.compact.uniq, provisional_markers)
      end

      report_progress(90, 'serializing_result')
      reconciled = reconcile_workbook(current_data, resolved_items, resolved_documents, provisional_markers)
      transfer.summary = transfer.summary.merge(result).merge('provisional_markers' => provisional_markers,
                                                               'progress' => 100, 'progress_phase' => 'completed')
      transfer.update!(state: 'applied', result_data: reconciled, file_data: nil)
      Cosmosys::OdsTransfer.where(project_id: project.id, direction: 'import', state: 'applied')
                           .where.not(id: transfer.id).update_all(result_data: nil)
      transfer
    rescue StandardError => error
      return transfer if transfer.reload.superseded?

      event!('error', 'application_failed', (@application_error_context || {}).merge(message: error.message))
      transfer.update!(state: 'failed', summary: transfer.summary.merge('application_exception' => error.class.name,
                                                                         'blocking' => true,
                                                                         'row_errors' => localized_error_summary,
                                                                         'progress_phase' => 'failed'))
      transfer
    end

    private

    def report_progress(percent, phase, details = {})
      @progress&.call(percent, phase, details)
    end

    def item_fields
      ITEM_FIELDS + Cosmosys::OdsItemFieldRegistry.names
    end

    def read_workbook
      with_workbook do |workbook|
        validate_item_sheet_columns!(workbook)
        {
          'manifest' => read_manifest(workbook),
          'items' => read_controlled_rows(workbook, 'Items', 'ItemsCtrl', ITEM_ID_HEADERS + %w[subject], 'csid'),
          'extra' => read_rows(workbook, 'ExtraFields', ITEM_ID_HEADERS, required: false),
          'documents' => read_controlled_rows(workbook, 'Documents', 'DocumentsCtrl', %w[source_id redmine_id title], 'source_id'),
          'catalog' => read_controlled_rows(workbook, 'Catalog', 'CatalogCtrl', %w[item markdown_reference], 'markdown_reference')
        }
      end
    end

    def validate_item_sheet_columns!(workbook)
      items = workbook.worksheets('Items') || raise(ImportError, 'Missing Items sheet')
      extra = workbook.worksheets('ExtraFields')
      return unless extra

      duplicates = (sheet_headers(items).keys & sheet_headers(extra).keys) - ['csid']
      return if duplicates.empty?

      raise ImportError, I18n.t(:error_cosmosys_ods_audit_repeat_columns, columns: duplicates.sort.join(', '))
    end

    def with_workbook
      OdsItems.load_rspreadsheet!
      Tempfile.create(['cosmosys-import', '.ods']) do |file|
        file.binmode
        file.write(transfer.file_data)
        file.flush
        yield ::Rspreadsheet.open(file.path)
      end
    end

    def read_manifest(workbook)
      sheet = workbook.worksheets('Cosmosys') || raise(ImportError, 'Missing Cosmosys manifest sheet')
      (1..64).each_with_object({}) do |row, values|
        key = sheet.cell(row, 1).value.to_s.strip
        values[key] = sheet.cell(row, 2).value.to_s if key.present?
      end
    end

    def read_rows(workbook, sheet_name, identity_headers, required: true)
      sheet = workbook.worksheets(sheet_name)
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_missing_sheet, sheet_name: sheet_name) if required && sheet.nil?
      return [] unless sheet

      headers = sheet_headers(sheet)
      empty = 0
      rows = []
      (2..MAX_ROWS).each do |row_number|
        values = headers.to_h { |name, column| [name, normalize_cell(sheet.cell(row_number, column).value)] }
        present = identity_headers.any? { |header| values[header].present? }
        if !present
          empty += 1
          break if empty >= EMPTY_ROW_LIMIT
          next
        end
        empty = 0
        rows << values.merge('_sheet' => sheet_name, '_row' => row_number)
      end
      rows
    end

    def normalize_cell(value)
      value = value.to_i if value.is_a?(Float) && value.to_i == value
      value.nil? ? '' : value.to_s
    end

    def read_controlled_rows(workbook, sheet_name, control_name, identity_headers, visible_key)
      rows = read_rows(workbook, sheet_name, identity_headers)
      control = workbook.worksheets(control_name) || raise(ImportError, "Missing #{control_name} sheet")
      headers = sheet_headers(control)
      missing = OdsExportService::CONTROL_HEADERS - headers.keys
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_control_columns, control_name: control_name, columns: missing.join(', ')) if missing.any?

      rows.each do |row|
        number = row.fetch('_row')
        visible_identity = row[visible_key].to_s
        control_identity = normalize_cell(control.cell(number, headers.fetch('row_key')).value)
        unless control_identity == visible_identity
          raise ImportError.new(I18n.t(:error_cosmosys_ods_audit_control_row, sheet_name: sheet_name, number: number, control_name: control_name),
                                sheet: sheet_name, row_number: number, field_name: visible_key,
                                entity_key: visible_identity.presence)
        end
        OdsExportService::CONTROL_HEADERS.drop(1).each do |field|
          row[field] = normalize_cell(control.cell(number, headers.fetch(field)).value)
        end
      end
      rows
    end

    def validate_manifest!(manifest)
      event!('error', 'unsupported_format', message: I18n.t(:error_cosmosys_ods_audit_unsupported_format, version: manifest['format_version'].inspect)) unless manifest['format_version'] == FORMAT_VERSION
      event!('error', 'wrong_project', message: I18n.t(:error_cosmosys_ods_audit_wrong_project, project: manifest['project_identifier'])) unless manifest['project_identifier'] == project.identifier
      event!('error', 'wrong_project_tree', message: I18n.t(:error_cosmosys_ods_audit_wrong_tree)) unless manifest['project_root_id'].to_i == project.project_root.id
      event!('error', 'missing_export_id', message: I18n.t(:error_cosmosys_ods_audit_missing_export)) if manifest['export_id'].blank?
    end

    def semantic_digest(data)
      canonical = {
        'format_version' => data.dig('manifest', 'format_version'),
        'export_id' => data.dig('manifest', 'export_id'),
        'project' => data.dig('manifest', 'project_identifier'),
        'items' => semantic_rows(data.fetch('items'), item_fields + %w[csid row_uuid]),
        'extra' => semantic_rows(data.fetch('extra'), data.fetch('extra').flat_map(&:keys).uniq - %w[_sheet _row base_signature base_values]),
        'documents' => semantic_rows(data.fetch('documents'), DOCUMENT_FIELDS + %w[redmine_id source_id row_uuid]),
        'catalog' => semantic_rows(data.fetch('catalog'), CATALOG_FIELDS + %w[row_uuid])
      }
      Digest::SHA256.hexdigest(JSON.generate(canonical))
    end

    def semantic_rows(rows, fields)
      rows.map { |row| fields.select { |field| row.key?(field) }.to_h { |field| [field, row[field].to_s] } }
    end

    def build_plan(data)
      validate_duplicate_rows!(data)
      extras = data.fetch('extra').index_by { |row| row['csid'] }
      item_rows = data.fetch('items').map { |row| (extras[row['csid']] || {}).merge(row) }
      item_counts = inspect_rows(item_rows, 'Item') { |row| resolve_item(row) }
      document_counts = inspect_rows(data.fetch('documents'), 'Document') { |row| resolve_document(row) }
      inspect_catalog_rows(data.fetch('catalog'), data)
      {
        'items' => item_counts,
        'documents' => document_counts,
        'catalog_refs' => { 'rows' => data.fetch('catalog').length },
        'event_counts' => transfer.events.group(:severity).count
      }
    end

    def validate_duplicate_rows!(data)
      [['Items', data.fetch('items'), 'row_uuid'], ['Documents', data.fetch('documents'), 'row_uuid'], ['Catalog', data.fetch('catalog'), 'row_uuid']].each do |sheet, rows, field|
        duplicates = rows.map { |row| row[field] }.reject(&:blank?).tally.select { |_key, count| count > 1 }.keys
        duplicates.each { |key| event!('error', 'duplicate_row_identity', sheet: sheet, entity_key: key, message: I18n.t(:error_cosmosys_ods_audit_duplicate_row, key: key)) }
      end
      duplicates = data.fetch('items').map { |row| row['csid'] }.reject(&:blank?).tally.select { |_key, count| count > 1 }.keys
      duplicates.each { |key| event!('error', 'duplicate_item_source', sheet: 'Items', entity_key: key, message: I18n.t(:error_cosmosys_ods_audit_duplicate_item, key: key)) }
    end

    def inspect_rows(rows, entity_type)
      counts = { 'create' => 0, 'update' => 0, 'unchanged' => 0 }
      rows.each do |row|
        entity = yield(row)
        changes = {}
        if entity
          changes = conflicting_changes(entity_type, entity, row)
          counts[changes.empty? ? 'unchanged' : 'update'] += 1
        else
          counts['create'] += 1
          validate_new_row_identity!(row, entity_type)
        end
        inspect_item_tracker(row, entity, changes) if entity_type == 'Item'
      end
      counts
    end

    def inspect_item_tracker(row, entity, changes)
      return if entity && !changes.key?('tracker')

      field = 'project'
      target_project = entity ? entity.project : row_project(row)
      field = 'tracker'
      tracker_for(entity ? changes['tracker'] : canonical_text(row['tracker']), target_project)
    rescue ImportError => error
      event!('error', "invalid_#{field}", row_context(row).merge(field_name: field,
        entity_type: 'Issue', entity_key: row['csid'], message: error.message))
    end

    def inspect_catalog_rows(rows, data)
      item_keys = data.fetch('items').map { |row| row['csid'] }
      document_keys = data.fetch('documents').flat_map { |row| [row['source_id'], row['redmine_id']] }.reject(&:blank?)
      rows.each do |row|
        event!('error', 'invalid_catalog_family', row_context(row).merge(message: I18n.t(:error_cosmosys_ods_audit_family, family: row['family']))) unless Cosmosys::DocumentCatalogEntry::FAMILIES.include?(row['family'])
        event!('error', 'unknown_catalog_item', row_context(row).merge(message: I18n.t(:error_cosmosys_ods_audit_unknown_item, item: row['item']))) unless item_keys.include?(row['item']) || resolve_item_by_key(row['item'])
        event!('error', 'unknown_catalog_document', row_context(row).merge(message: I18n.t(:error_cosmosys_ods_audit_unknown_document, document: row['document']))) unless document_keys.include?(row['document']) || resolve_document_by_key(row['document'])
      end
    end

    def conflicting_changes(entity_type, entity, row)
      fields = entity_type == 'Item' ? item_fields : DOCUMENT_FIELDS
      base = parse_base(row)
      current = entity_type == 'Item' ? current_item_values(entity) : current_document_values(entity)
      fields.each_with_object({}) do |field, changes|
        next unless row.key?(field)
        proposed = canonical_text(row[field])
        original = canonical_text(base[field])
        now = canonical_text(current[field])
        next if proposed == original
        if now != original && now != proposed
          event!('conflict', 'concurrent_field_change', row_context(row).merge(field_name: field, entity_type: entity_type, entity_key: entity_identifier(entity), message: I18n.t(:error_cosmosys_ods_audit_changed_field, field: field), details: { 'base' => original, 'current' => now, 'proposed' => proposed }))
          next
        end
        changes[field] = proposed
      end
    end

    def validate_new_row_identity!(row, entity_type)
      if row['row_uuid'].blank?
        event!('error', 'missing_row_uuid', row_context(row).merge(entity_type: entity_type, message: I18n.t(:error_cosmosys_ods_audit_row_uuid)))
      end
      if entity_type == 'Item' && row['csid'].blank?
        event!('error', 'uncalculated_formula', row_context(row).merge(field_name: 'csid', message: I18n.t(:error_cosmosys_ods_audit_recalculate_items)))
      elsif entity_type == 'Document' && row['source_id'].blank?
        event!('error', 'uncalculated_formula', row_context(row).merge(field_name: 'source_id', message: I18n.t(:error_cosmosys_ods_audit_recalculate_documents)))
      end
    end

    def apply_items!(rows, extra_rows, resolved, result)
      extras = extra_rows.index_by { |row| row['csid'] }
      rows.each do |row|
        with_application_row(row, entity_type: 'Issue', entity_key: row['csid']) do
          issue = resolve_item(row)
          new_record = issue.nil?
          issue ||= Issue.new(project: row_project(row), author: user)
          apply_item_fields(issue, (extras[row['csid']] || {}).merge(row), new_record: new_record)
          issue.notify = false
          issue.save! if new_record || issue.changed?
          resolved[row['csid']] = issue
          record_identity!(row, 'Issue', issue.id) if new_record
          result[new_record ? 'created_items' : 'updated_items'] += 1
        end
      end
    end

    def apply_item_fields(issue, row, new_record:)
      base = parse_base(row)
      current = current_item_values(issue)
      proposed = item_fields.select { |field| row.key?(field) }.to_h { |field| [field, canonical_text(row[field])] }
      allowed = safe_proposals(base, current, proposed, row, issue)
      issue.project = row_project(row) if new_record
      issue.tracker = tracker_for(new_record ? canonical_text(row['tracker']) : allowed['tracker'], issue.project) if new_record || allowed.key?('tracker')
      issue.status ||= IssueStatus.sorted.first
      issue.priority ||= IssuePriority.default || IssuePriority.active.sorted.first
      issue.subject = normalized_text(allowed.fetch('subject', row['subject'].presence || row['csid']), row, 'subject') if new_record || allowed.key?('subject')
      issue.description = normalized_text(allowed.fetch('description', row['description']), row, 'description') if new_record || allowed.key?('description')
      assign_status(issue, allowed['status'], row) if allowed.key?('status') && !(new_record && allowed['status'].blank?)
      if allowed.key?('priority') && !(new_record && allowed['priority'].blank?)
        issue.priority = IssuePriority.active.find_by(name: allowed['priority'])
      end
      issue.done_ratio = allowed['done_ratio'].to_i if allowed.key?('done_ratio')
      issue.estimated_hours = allowed['estimated_hours'].presence if allowed.key?('estimated_hours')
      assign_assignee(issue, allowed['assignee'], row) if allowed.key?('assignee')
      issue.fixed_version = issue.project.versions.find_by(name: allowed['version']) if allowed.key?('version')
      issue.category = issue.project.issue_categories.find_by(name: allowed['category']) if allowed.key?('category')
      issue.start_date = parse_date(allowed['start_date']) if allowed.key?('start_date')
      issue.due_date = parse_date(allowed['due_date']) if allowed.key?('due_date')
      apply_custom_fields(issue, row)
      Cosmosys::OdsItemFieldRegistry.apply(issue, allowed)
    end

    def safe_proposals(base, current, proposed, row, entity)
      proposed.each_with_object({}) do |(field, value), safe|
        next if value == canonical_text(base[field]) && entity.persisted?
        if entity.persisted? && canonical_text(current[field]) != canonical_text(base[field]) && canonical_text(current[field]) != value
          next
        end
        safe[field] = value
      end
    end

    def assign_status(issue, name, row)
      status = IssueStatus.find_by(name: name)
      unless status
        event!('warning', 'unknown_status', row_context(row).merge(field_name: 'status', message: I18n.t(:error_cosmosys_ods_audit_unknown_status, name: name)))
        return
      end
      allowed = issue.new_record? ? [status] : issue.new_statuses_allowed_to(user)
      if issue.new_record? || allowed.include?(status) || issue.status == status
        issue.status = status
      else
        event!('warning', 'workflow_rejected', row_context(row).merge(field_name: 'status', entity_key: issue.csid, message: I18n.t(:error_cosmosys_ods_audit_workflow, from: issue.status&.name, name: name)))
      end
    end

    def assign_assignee(issue, login, row)
      if login.blank?
        issue.assigned_to = nil
        return
      end
      candidate = User.find_by(login: login)
      if candidate && issue.assignable_users.include?(candidate)
        issue.assigned_to = candidate
      else
        event!('warning', 'unknown_assignee', row_context(row).merge(field_name: 'assignee', message: I18n.t(:error_cosmosys_ods_audit_assignee, login: login)))
      end
    end

    def apply_custom_fields(issue, row)
      fields = IssueCustomField.where(name: row.keys).index_by(&:name)
      return if fields.empty?
      values = fields.to_h { |name, field| [field.id, row[name]] }
      issue.custom_field_values = values
    end

    def apply_item_hierarchy_and_relations!(rows, extra_rows, resolved)
      extras = extra_rows.index_by { |row| row['csid'] }
      rows.each do |item_row|
        with_application_row(item_row, entity_type: 'Issue', entity_key: item_row['csid']) do
        # csid joins both sheets. Items remains authoritative while ExtraFields
        # contributes fields absent from the visible grid (fsubject is merely
        # a formula reference and therefore has a distinct name).
        row = (extras[item_row['csid']] || {}).merge(item_row)
        issue = resolved.fetch(row['csid']).reload
        if row.key?('parent')
          parent = row['parent'].present? ? resolved[row['parent']] || resolve_item_by_key(row['parent']) : nil
          raise ImportError, I18n.t(:error_cosmosys_ods_audit_unknown_parent, parent: row['parent']) if row['parent'].present? && parent.nil?
          # Redmine's parent_issue_id= stores a virtual @parent_issue and only
          # copies it to parent_id from its before_save callback. Therefore
          # changed? remains false until save runs and cannot guard this write.
          if issue.parent_id != parent&.id
            issue.parent_issue_id = parent&.id
            issue.save!
          end
        end
        reconcile_relations!(issue, row, resolved)
        end
      end

      restore_imported_sibling_order!(rows, resolved)
    end

    def restore_imported_sibling_order!(rows, resolved)
      rows.filter_map { |row| resolved[row['csid']] }.group_by { |issue| [issue.project_id, issue.reload.parent_id] }.each_value do |imported|
        scope = Cosmosys::SiblingOrder.sibling_scope(imported.first)
        imported_by_id = imported.index_by(&:id)
        siblings = scope.reorder(:csposition, :id).to_a
        occupied = siblings.reject { |issue| imported_by_id.key?(issue.id) }.map(&:csposition)
        slots = if occupied.empty?
                  (1..imported.size).to_a
                else
                  imported.map(&:csposition).compact.reject { |position| occupied.include?(position) }.uniq.sort
                end
        last = siblings.map(&:csposition).compact.max || 0
        while slots.size < imported.size
          last += 1
          slots << last
        end
        # ODS may reorder the supplied siblings, not renumber omitted items.
        imported.each_with_index { |issue, index| issue.update_column(:csposition, slots[index]) unless issue.csposition == slots[index] }
      end
    end

    def reconcile_relations!(issue, row, resolved)
      { 'blocking_items' => 'blocks', 'precedent_items' => 'precedes', 'related_items' => 'relates' }.each do |field, type|
        next unless row.key?(field)
        references = type == 'precedes' ? parse_precedent_references(row[field]) : split_references(row[field]).map { |key| [key, 0] }
        desired_sources = references.filter_map do |key, delay|
          source = resolved[key] || resolve_item_by_key(key)
          [key, source, delay] if source
        end.uniq { |_key, source, _delay| source.id }
        desired = desired_sources.map { |_key, source, _delay| source.id }
        existing = issue.relations_to.select { |relation| relation.relation_type == type }
        existing.each { |relation| relation.destroy! unless desired.include?(relation.issue_from_id) }
        existing_by_source_id = existing.index_by(&:issue_from_id)
        desired_sources.each do |_source_key, source, delay|
          relation = existing_by_source_id[source.id]
          if relation
            relation.update!(delay: delay) if type == 'precedes' && relation.delay.to_i != delay
          else
            IssueRelation.create!(issue_from: source, issue_to: issue, relation_type: type,
                                  delay: type == 'precedes' ? delay : 0)
          end
        end
      end
    end

    def parse_precedent_references(value)
      split_references(value).map do |entry|
        match = entry.match(/\A(.+?)\s+\((-?\d+)\)\z/)
        unless match
          raise ImportError, I18n.t(:error_cosmosys_ods_audit_invalid_precedent, entry: entry.inspect) if entry.include?('(') || entry.end_with?(')')

          next [entry, 0]
        end

        [match[1], Integer(match[2])]
      end
    end

    def apply_documents!(rows, resolved, result)
      rows.each do |row|
        with_application_row(row, entity_type: 'Document', entity_key: row['source_id']) do
        document = resolve_document(row)
        new_record = document.nil?
        document ||= Document.new(project: row_project(row))
        base = parse_base(row)
        current = current_document_values(document)
        proposed = DOCUMENT_FIELDS.select { |field| row.key?(field) }.to_h { |field| [field, canonical_text(row[field])] }
        safe = safe_proposals(base, current, proposed, row, document)
        document.title = normalized_text(safe.fetch('title', row['title']), row, 'title') if new_record || safe.key?('title')
        document.description = normalized_text(safe.fetch('description', row['description']), row, 'description') if new_record || safe.key?('description')
        document.external_code = safe['external_code'] if safe.key?('external_code')
        document.csys_document_version = safe['document_version'] if safe.key?('document_version')
        if safe.key?('document_date')
          document.csys_document_date = safe['document_date'].blank? ? nil : Date.iso8601(safe['document_date'].to_s)
        end
        if new_record || safe.key?('category')
          category = DocumentCategory.active.find_by(name: safe.fetch('category', row['category']))
          raise ImportError, I18n.t(:error_cosmosys_ods_audit_unknown_category, category: row['category']) unless category
          document.category = category
        end
        document.save!
        resolved[row['source_id']] = document
        resolved[document.id.to_s] = document
        resolved["d#{document.id}"] = document
        record_identity!(row, 'Document', document.id) if new_record
        result[new_record ? 'created_documents' : 'updated_documents'] += 1
        end
      end
    end

    def apply_catalog!(rows, items, documents, provisional, result)
      rows.each do |row|
        with_application_row(row, entity_type: 'Cosmosys::CatalogRef', entity_key: row['markdown_reference']) do
        issue = items[row['item']] || resolve_item_by_key(row['item']) || raise(ImportError, "Unknown catalog item #{row['item']}")
        document = documents[row['document']] || resolve_document_by_key(row['document']) || raise(ImportError, "Unknown catalog document #{row['document']}")
        catalog_ref = resolve_catalog_ref(row)
        new_record = catalog_ref.nil?
        if catalog_ref && (catalog_ref.issue_id != issue.id || catalog_ref.document_id != document.id || catalog_ref.family != row['family'])
          raise ImportError, I18n.t(:error_cosmosys_ods_audit_changed_reference, reference: row['markdown_reference'])
        end
        entry = Cosmosys::DocumentCatalogEntry.find_or_create_for!(document: document, family: row['family'])
        catalog_ref ||= Cosmosys::CatalogRef.new(issue: issue, document_catalog_entry: entry)
        catalog_ref.sense = normalized_text(row['sense'], row, 'sense')
        catalog_ref.location = normalized_text(row['location'], row, 'location')
        catalog_ref.save!
        if row['markdown_reference'].start_with?('document:dii')
          provisional[row['markdown_reference']] = catalog_ref.markdown_reference
        end
        record_identity!(row, 'Cosmosys::CatalogRef', catalog_ref.id) if new_record
        result[new_record ? 'created_catalog_refs' : 'updated_catalog_refs'] += 1
        end
      end
    end

    def replace_provisional_markers!(issues, replacements)
      return if replacements.empty?
      issues.each do |issue|
        changed = false
        text = issue.description.to_s
        replacements.each do |source, target|
          replaced = text.gsub(source, target)
          changed ||= replaced != text
          text = replaced
        end
        next unless changed
        issue.description = text
        issue.save!
      end
    end

    def reconcile_workbook(data, items, documents, provisional)
      with_workbook do |workbook|
        item_replacements = items.transform_values(&:csid)
        document_replacements = documents.transform_values { |document| "d#{document.id}" }
        replace_sheet_values(workbook.worksheets('Items'), 'csid', item_replacements)
        replace_sheet_values(workbook.worksheets('ItemsCtrl'), 'row_key', item_replacements)
        replace_sheet_values(workbook.worksheets('Documents'), 'source_id', document_replacements)
        replace_sheet_values(workbook.worksheets('DocumentsCtrl'), 'row_key', document_replacements)
        sheet = workbook.worksheets('Catalog')
        headers = sheet_headers(sheet)
        (2..sheet.rowcount).each do |row|
          marker = sheet.cell(row, headers['markdown_reference']).value.to_s
          sheet.cell(row, headers['markdown_reference']).value = provisional[marker] if provisional.key?(marker)
        end
        replace_sheet_values(workbook.worksheets('CatalogCtrl'), 'row_key', provisional)
        Cosmosys::OdsProtectionService.apply!(workbook, project: project)
        output = StringIO.new(''.b)
        workbook.save(output)
        Cosmosys::OdfPackageNormalizer.call(output.string, expected_mimetype: OdsExportService::CONTENT_TYPE)
      end
    end

    def replace_sheet_values(sheet, header, mapping)
      headers = sheet_headers(sheet)
      column = headers[header]
      return unless column
      (2..sheet.rowcount).each do |row|
        value = sheet.cell(row, column).value.to_s
        replacement = mapping[value]
        sheet.cell(row, column).value = replacement if replacement.present?
      end
    end

    def resolve_item(row)
      identity_entity(row, 'Issue') || resolve_item_by_key(row['csid']) || (Issue.find_by(id: row['redmine_id']) if row['redmine_id'].present?)
    end

    def resolve_item_by_key(key)
      return if key.blank? || key.start_with?('n')
      Issue.where(project_id: project.project_root.self_and_descendants.select(:id))
           .find_by(Issue.arel_table[:csid].lower.eq(key.downcase))
    end

    def resolve_document(row)
      identity_entity(row, 'Document') || resolve_document_by_key(row['source_id']) || (Document.find_by(id: row['redmine_id']) if row['redmine_id'].present?)
    end

    def resolve_document_by_key(key)
      id = key.to_s.sub(/\Ad/, '')
      return unless id.match?(/\A\d+\z/)
      Document.where(project_id: project.project_root.self_and_descendants.select(:id)).find_by(id: id)
    end

    def resolve_catalog_ref(row)
      identity_entity(row, 'Cosmosys::CatalogRef') || begin
        id = row['markdown_reference'].to_s[/\Adocument:di(\d+)\z/, 1]
        Cosmosys::CatalogRef.find_by(id: id) if id
      end
    end

    def identity_entity(row, entity_type)
      return if row['row_uuid'].blank?
      identity = Cosmosys::OdsImportIdentity.find_by(project_id: project.id, export_id: transfer.export_id, row_uuid: row['row_uuid'], entity_type: entity_type)
      entity_type.constantize.find_by(id: identity.entity_id) if identity
    end

    def record_identity!(row, entity_type, entity_id)
      return if row['row_uuid'].blank?
      Cosmosys::OdsImportIdentity.find_or_create_by!(project: project, export_id: transfer.export_id, row_uuid: row['row_uuid']) do |identity|
        identity.entity_type = entity_type
        identity.entity_id = entity_id
      end
    end

    def row_project(row)
      identifier = row['project'].presence || project.identifier
      candidate = project.project_root.self_and_descendants.find_by(identifier: identifier)
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_outside_tree, identifier: identifier) unless candidate
      candidate
    end

    def tracker_for(name, target_project)
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_tracker_required) if name.blank?

      tracker = Tracker.find_by(name: name)
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_unknown_tracker, name: name.inspect) unless tracker
      raise ImportError, I18n.t(:error_cosmosys_ods_audit_unavailable_tracker, name: name.inspect, project: target_project.identifier) unless target_project.trackers.exists?(tracker.id)
      tracker
    end

    def parse_base(row)
      JSON.parse(row['base_values'].presence || '{}')
    rescue JSON::ParserError
      {}
    end

    def current_item_values(issue)
      return {} unless issue.persisted?
      {
        'project' => issue.project.identifier, 'subject' => issue.subject, 'description' => issue.description,
        'tracker' => issue.tracker&.name, 'status' => issue.status&.name, 'parent' => issue.parent&.csid,
        'blocking_items' => relation_csids(issue, 'blocks'), 'precedent_items' => relation_csids(issue, 'precedes'),
        'related_items' => relation_csids(issue, 'relates'), 'done_ratio' => issue.done_ratio,
        'estimated_hours' => issue.estimated_hours, 'assignee' => issue.assigned_to&.login,
        'priority' => issue.priority&.name, 'version' => issue.fixed_version&.name,
        'category' => issue.category&.name, 'start_date' => issue.start_date, 'due_date' => issue.due_date
      }.merge(Cosmosys::OdsItemFieldRegistry.values_for(issue))
    end

    def current_document_values(document)
      return {} unless document.persisted?
      {
        'project' => document.project.identifier,
        'title' => document.title,
        'category' => document.category&.name,
        'external_code' => document.external_code,
        'document_date' => document.csys_document_date,
        'document_version' => document.csys_document_version,
        'description' => document.description
      }
    end

    def relation_csids(issue, type)
      relations = issue.relations_to.select { |relation| relation.relation_type == type }
      return relations.filter_map { |relation| relation.issue_from&.csid }.sort.join(',') unless type == 'precedes'

      issue.relations_to.select { |relation| relation.relation_type == 'precedes' }
        .filter_map do |relation|
          source = relation.issue_from
          next unless source

          delay = relation.delay.to_i
          delay.zero? ? source.csid : "#{source.csid} (#{delay})"
        end
        .sort_by { |entry| entry.sub(/\s+\(-?\d+\)\z/, '') }
        .join(',')
    end

    def split_references(value)
      value.to_s.split(',').map(&:strip).reject(&:blank?)
    end

    def normalized_text(value, row, field)
      result = OdsTextNormalizer.call(value)
      result.repairs.each { |repair| event!('info', "text_#{repair}", row_context(row).merge(field_name: field, message: I18n.t(:error_cosmosys_ods_audit_text_repair, repair: repair, field: field))) }
      result.text
    end

    def canonical_text(value)
      OdsTextNormalizer.call(value).text
    end

    def parse_date(value)
      value.present? ? Date.parse(value.to_s) : nil
    rescue Date::Error
      nil
    end

    def entity_identifier(entity)
      entity.respond_to?(:csid) ? entity.csid : entity.id.to_s
    end

    def row_context(row)
      { sheet: row['_sheet'], row_number: row['_row'] }
    end

    def with_application_row(row, entity_type:, entity_key: nil)
      yield
    rescue StandardError
      @application_error_context = row_context(row).merge(entity_type: entity_type, entity_key: entity_key.presence)
      raise
    end

    def localized_error_summary
      transfer.events.where(severity: 'error').where.not(sheet: nil).order(:id).map do |event|
        { 'sheet' => event.sheet, 'row' => event.row_number, 'field' => event.field_name,
          'entity_type' => event.entity_type, 'entity_key' => event.entity_key, 'message' => event.message }.compact
      end
    end

    def event!(severity, code, attributes = {})
      details = attributes.delete(:details)
      transfer.events.create!({ severity: severity, code: code, message: code }.merge(attributes).merge(details: details || {}))
    end

    def clear_events!
      transfer.events.delete_all
    end

    def sheet_headers(sheet)
      (1..128).each_with_object({}) do |column, headers|
        name = sheet.cell(1, column).value.to_s.strip
        next if name.blank?

        if %w[Items ExtraFields].include?(sheet.name)
          field = OdsItemFieldRegistry.fields[name]
          if field && field.header != name
            raise ImportError, I18n.t(:error_cosmosys_ods_audit_obsolete_header, sheet: sheet.name, name: name, header: field.header)
          end
          name = OdsItemFieldRegistry.canonical_name(name)
        end
        raise ImportError, I18n.t(:error_cosmosys_ods_audit_repeated_header, sheet: sheet.name, name: name) if headers.key?(name)

        headers[name] = column
      end
    end
  end
end
