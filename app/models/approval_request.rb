class ApprovalRequest < ApplicationRecord
  RETURN_MODES = %w[employee level].freeze
  ReturnTargetOption = Struct.new(
    :value,
    :label,
    :submit_label,
    :remark_label,
    :remark_placeholder,
    keyword_init: true
  )
  TrailStep = Struct.new(
    :level,
    :employee_master,
    :from_user,
    :previous_action,
    :current_action,
    :status,
    :actioned_at,
    :remark,
    :approval_request,
    keyword_init: true
  ) do
    def action_label
      employee = employee_master
      return "Unassigned (Employee)" unless employee

      "#{employee.name} (#{employee.designation.presence || 'Employee'})"
    end

    def current_action_label
      current_action.presence || "Approval"
    end

    def previous_action_label
      previous_action.presence || "-"
    end

    def proposal_create_step?
      level == 1 && current_action.to_s.strip == "Proposal Create"
    end

    def effective_status
      is_initial_step = level == 1 && (previous_action.to_s.strip == "NA" || previous_action.to_s.strip.blank?) && current_action.to_s.strip == "Proposal Create"
      is_initial_step ? "approved" : status
    end

    def effective_status_label
      WorkflowLevelNaming.approval_status_label_for(self, approval_request: approval_request)
    end

    def show_status_in_trail?
      !proposal_create_step?
    end
  end

  belongs_to :approval_channel
  belongs_to :approvable, polymorphic: true
  has_many :approval_steps, -> { order(:level) }, dependent: :destroy

  STATUSES = %w[pending approved returned rejected].freeze

  validates :status, inclusion: { in: STATUSES }
  validates :return_mode, inclusion: { in: RETURN_MODES }, allow_nil: true

  scope :active_workflow, -> { where.not(status: %w[approved rejected]) }

  # HIDDEN_VENDOR_STAKEHOLDERS (e.g. ASA on PAPL): approvals of that
  # stakeholder's vendors, quotations and agreements are not shown. Empty
  # (as on ASA): every approval shows.
  scope :visible_in_app, lambda {
    names = VendorRegistration.hidden_stakeholder_names
    next all if names.empty?

    hidden_ids = StakeholderCategory.where("LOWER(TRIM(name)) IN (?)", names).select(:id)
    hidden_quotations = QuotationProposal.joins(:theme).where(themes: { stakeholder_category_id: hidden_ids }).select(:id)
    where.not(approvable_type: "VendorRegistration", approvable_id: VendorRegistration.where(stakeholder_category_id: hidden_ids).select(:id))
      .where.not(approvable_type: "QuotationProposal", approvable_id: hidden_quotations)
      .where.not(approvable_type: "QuotationProposalVendor", approvable_id: QuotationProposalVendor.where(quotation_proposal_id: hidden_quotations).select(:id))
  }

  def self.sync_scope!(scope)
    scope.find_each(&:ensure_channel_steps_synced!)
  end

  def current_step
    current_steps.first
  end

  def current_steps
    approval_steps.where(status: "pending").order(:level)
  end

  def committee_parallel_flow?
    approvable.is_a?(QuotationProposal)
  end

  def ensure_channel_steps_synced!
    if approvable.is_a?(QuotationProposal)
      approvable.sync_committee_steps_from_approval_request!
      return
    end

    return if approval_steps_snapshot_present?
    return unless approval_channel.present?

    creator_email = approvable.try(:user).try(:email).to_s.strip.downcase
    steps_by_level = approval_steps.index_by(&:level)
    steps_changed = false

    approval_channel.flow_steps.each_with_index do |channel_step, index|
      level = channel_step.step_number || index + 1
      prev_act = channel_step.previous_action.to_s.strip
      curr_act = channel_step.current_action.to_s.strip
      approver_email = channel_step.to_responsible_user&.email_id.to_s.strip.downcase
      initial_step = index.zero? && (
        ((prev_act == "NA" || prev_act.blank?) && curr_act == "Proposal Create") ||
        (approver_email == creator_email && creator_email.present?)
      )

      target_attributes = {
        employee_master: channel_step.to_responsible_user,
        from_user: channel_step.try(:from_user),
        previous_action: channel_step.previous_action,
        current_action: channel_step.current_action
      }
      target_status = inferred_synced_step_status(level, initial_step: initial_step)
      target_actioned_at = initial_step ? (approval_steps.find_by(level: level)&.actioned_at || created_at || Time.current) : nil

      existing_step = steps_by_level[level]
      if existing_step.present?
        next unless syncable_step?(existing_step)

        sync_updates = target_attributes.dup
        sync_updates[:status] = target_status if existing_step.status != target_status
        sync_updates[:actioned_at] = target_actioned_at if existing_step.actioned_at != target_actioned_at

        if step_needs_update?(existing_step, target_attributes) || sync_updates.keys.any? { |key| ![:employee_master, :from_user, :previous_action, :current_action].include?(key) }
          existing_step.update!(sync_updates)
          steps_changed = true
        end
        next
      end

      next if status.in?(%w[approved rejected])

      approval_steps.create!(
        target_attributes.merge(
          level: level,
          status: target_status,
          actioned_at: target_actioned_at
        )
      )
      steps_changed = true
    end

    approval_steps.reset if steps_changed
  end

  def trail_steps
    stored_steps = approval_steps.to_a
    return stored_steps if approvable.is_a?(QuotationProposal)
    return stored_steps if stored_steps.any?

    channel_steps = approval_channel&.flow_steps.to_a
    return approval_steps if channel_steps.empty?

    channel_steps.map.with_index do |channel_step, index|
      level = channel_step.step_number || index + 1
      TrailStep.new(
        level: level,
        employee_master: channel_step.to_responsible_user,
        from_user: channel_step.try(:from_user),
        previous_action: channel_step.previous_action,
        current_action: channel_step.current_action,
        status: inferred_trail_status_for(level),
        actioned_at: nil,
        remark: nil,
        approval_request: self
      )
    end
  end

  def first_actionable_step
    approval_steps.detect { |step| !step.proposal_create_step? } || approval_steps.first
  end

  def last_actionable_step
    approval_steps.reject(&:proposal_create_step?).max_by(&:level) || approval_steps.max_by(&:level)
  end

  def next_sequential_step_after(step)
    approval_steps
      .where("level > ?", step.level)
      .order(:level)
      .detect { |candidate| candidate.status != "approved" }
  end

  def pending_step_for(employee)
    approval_steps.find_by!(employee_master: employee, status: "pending")
  end

  def previous_return_target_for(step = current_step)
    return_level_targets_for(step).max_by(&:level)
  end

  def employee_return_pending?
    status == "returned" && return_mode == "employee"
  end

  def level_return_pending?
    status == "pending" && return_mode == "level" && returned_by_level.present? && returned_to_level.present?
  end

  def reference_label
    approvable.try(:display_name) || "#{approvable_type} ##{approvable_id}"
  end

  def current_approver_label
    pending_steps = current_steps.to_a
    return "-" if pending_steps.empty?

    if committee_parallel_flow?
      pending_steps.map { |step| "#{WorkflowLevelNaming.humanize_level_label(step.level)} - #{step.action_label}" }.join(", ")
    else
      step = pending_steps.first
      "#{step.action_label} - #{step.current_action_label}"
    end
  end

  def current_level_label
    pending_steps = current_steps.to_a
    return "-" if pending_steps.empty?

    if committee_parallel_flow?
      pending_steps.map { |step| WorkflowLevelNaming.humanize_level_label(step.level) }.join(", ")
    else
      WorkflowLevelNaming.humanize_level_label(pending_steps.first.level)
    end
  end

  def current_action_summary
    pending_steps = current_steps.to_a
    return "-" if pending_steps.empty?

    if committee_parallel_flow?
      pending_steps.map(&:current_action_label).join(", ")
    else
      pending_steps.first.current_action_label
    end
  end

  def status_label
    if level_return_pending?
      return "#{WorkflowLevelNaming.humanize_level_label(returned_by_level)} Return To #{WorkflowLevelNaming.humanize_level_label(returned_to_level)}"
    end

    if employee_return_pending? && returned_by_level.present?
      return "#{WorkflowLevelNaming.humanize_level_label(returned_by_level)} Return To Employee"
    end

    return "Returned" if status == "returned"
    return "Rejected" if status == "rejected"

    status.capitalize
  end

  def latest_remark
    approval_steps.where.not(remark: [nil, ""]).order(actioned_at: :desc, updated_at: :desc).pick(:remark)
  end

  def employee_return_step
    return unless employee_return_pending? && returned_by_level.present?

    approval_steps
      .where(level: returned_by_level, status: "returned")
      .order(actioned_at: :desc, updated_at: :desc)
      .first
  end

  def employee_return_actor_label
    step = employee_return_step
    return "-" unless step

    action_name = step.current_action_label
    action_name.present? ? "#{step.employee_master.name} (#{action_name})" : step.employee_master.name
  end

  def employee_return_remark
    employee_return_step&.remark.presence || latest_remark
  end

  def approval_history_label
    trail_steps.map do |step|
      detail = "Step #{step.level} #{step.action_label} [#{step.previous_action_label} -> #{step.current_action_label}]: #{step.effective_status_label}"
      detail = "#{detail} on #{step.actioned_at.strftime('%d-%m-%Y %H:%M')}" if step.actioned_at.present?
      step.remark.present? ? "#{detail} (#{step.remark})" : detail
    end.join(" | ")
  end

  def approve!(employee:, remark: nil)
    step = pending_step_for(employee)

    if committee_parallel_flow?
      transaction do
        step.update!(status: "approved", remark: remark, actioned_at: Time.current)

        remaining_pending_steps = current_steps.to_a
        if remaining_pending_steps.any?
          update!(
            current_level: remaining_pending_steps.min_by(&:level).level,
            status: "pending",
            return_mode: nil,
            returned_by_level: nil,
            returned_to_level: nil
          )
        else
          finish_committee_decision!(employee: employee, remark: remark)
        end
      end

      sync_quotation_proposal!
      return
    end

    step.update!(status: "approved", remark: remark, actioned_at: Time.current)

    next_step = next_sequential_step_after(step)
    if next_step
      next_step.update!(status: "pending", actioned_at: nil) unless next_step.status == "pending"
      update!(current_level: next_step.level, status: "pending", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      NotificationDispatcher.notify_approval_step(self, next_step, previous_step: step)
    else
      update!(current_level: nil, status: "approved", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      approvable.generate_vendor_qr_tokens! if approvable.is_a?(QuotationProposal)
      NotificationDispatcher.notify_request_completed(self, status: "approved", actor: employee, remark: remark)
    end

    sync_quotation_proposal!
  end

  def reject!(employee:, remark:)
    step = pending_step_for(employee)

    # Committee: a rejection is recorded, but the other members still give
    # their decision; the result is decided once everyone has decided (any
    # rejection then rejects it). The others are told who rejected and why.
    if committee_parallel_flow?
      remaining_pending_steps = []
      transaction do
        step.update!(status: "rejected", remark: remark, actioned_at: Time.current)

        remaining_pending_steps = current_steps.to_a
        if remaining_pending_steps.any?
          update!(current_level: remaining_pending_steps.min_by(&:level).level, status: "pending", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
        else
          finish_committee_decision!(employee: employee, remark: remark)
        end
      end

      NotificationDispatcher.notify_committee_member_rejected(self, actor: employee, rejected_step: step, remark: remark) if remaining_pending_steps.any?
      sync_quotation_proposal!
      return
    end

    step.update!(status: "rejected", remark: remark, actioned_at: Time.current)
    update!(current_level: nil, status: "rejected", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
    NotificationDispatcher.notify_request_completed(self, status: "rejected", actor: employee, remark: remark)
    sync_quotation_proposal!
  end

  # Every committee member has decided: all approved -> approved; any
  # rejection -> rejected (with every rejection reason in the notification).
  def finish_committee_decision!(employee:, remark:)
    rejected_steps = approval_steps.includes(:employee_master).where(status: "rejected").order(:level).to_a

    if rejected_steps.any?
      update!(current_level: nil, status: "rejected", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      reasons = rejected_steps.map { |rejected| "#{rejected.employee_master&.name}: #{rejected.remark.presence || '-'}" }.join("; ")
      NotificationDispatcher.notify_request_completed(self, status: "rejected", actor: rejected_steps.first.employee_master, remark: reasons)
    else
      update!(current_level: nil, status: "approved", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      approvable.generate_vendor_qr_tokens! if approvable.is_a?(QuotationProposal)
      NotificationDispatcher.notify_request_completed(self, status: "approved", actor: employee, remark: remark)
    end
  end

  def return_to_employee!(employee:, remark:)
    step = pending_step_for(employee)

    if committee_parallel_flow?
      transaction do
        step.update!(status: "returned", remark: remark, actioned_at: Time.current)
        approval_steps.where.not(id: step.id).where(status: %w[pending waiting]).update_all(status: "waiting", remark: nil, actioned_at: nil)
        update!(current_level: nil, status: "returned", return_mode: "employee", returned_by_level: step.level, returned_to_level: nil)
      end

      NotificationDispatcher.notify_request_returned(self, actor: employee, remark: remark)
      sync_quotation_proposal!
      return
    end

    step.update!(status: "returned", remark: remark, actioned_at: Time.current)
    update!(current_level: nil, status: "returned", return_mode: "employee", returned_by_level: step.level, returned_to_level: nil)
    NotificationDispatcher.notify_request_returned(self, actor: employee, remark: remark)
    sync_quotation_proposal!
  end

  def return_to_previous_level!(employee:, remark:)
    step = pending_step_for(employee)
    previous_step = previous_return_target_for(step)
    raise ActiveRecord::RecordNotFound, "No previous approver level found" unless previous_step

    return_to_level!(employee: employee, target_level: previous_step.level, remark: remark)
  end

  def return_to_level!(employee:, target_level:, remark:)
    step = pending_step_for(employee)
    target_level = target_level.to_i
    target_step = return_level_targets_for(step).find { |candidate| candidate.level == target_level }
    raise ActiveRecord::RecordNotFound, "Selected approver level was not found" unless target_step

    transaction do
      step.update!(status: "returned", remark: remark, actioned_at: Time.current)

      approval_steps.where(level: (target_step.level + 1)...step.level).each do |intermediate_step|
        intermediate_step.update!(status: "waiting", remark: nil, actioned_at: nil)
      end

      target_step.update!(status: "pending", remark: nil, actioned_at: nil)
      update!(
        current_level: target_step.level,
        status: "pending",
        return_mode: "level",
        returned_by_level: step.level,
        returned_to_level: target_step.level
      )
      NotificationDispatcher.notify_request_returned_to_step(self, actor: employee, remark: remark, target_step: target_step)
    end

    sync_quotation_proposal!
  end

  def restart_after_revision!
    return if approval_steps.empty?

    transaction do
      approval_steps.order(:level).each do |step|
        reset_attributes = { status: "waiting", remark: nil, actioned_at: nil }
        if step.proposal_create_step?
          reset_attributes[:status] = "approved"
          reset_attributes[:actioned_at] = Time.current
        end
        step.update!(reset_attributes)
      end

      next_pending_step = first_actionable_step
      if next_pending_step.present?
        next_pending_step.update!(status: "pending")
        update!(current_level: next_pending_step.level, status: "pending", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
        NotificationDispatcher.notify_approval_step(self, next_pending_step)
      else
        update!(current_level: nil, status: "approved", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      end
    end

    sync_quotation_proposal!
  end
  def resubmit_after_return!
    return unless employee_return_pending?

    if committee_parallel_flow?
      transaction do
        approval_steps.order(:level).each do |step|
          step.update!(status: "pending", remark: nil, actioned_at: nil)
        end

        next_pending_step = current_steps.first

        if next_pending_step.present?
          update!(current_level: next_pending_step.level, status: "pending", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
          NotificationDispatcher.notify_pending_approval_steps(self)
        else
          update!(current_level: nil, status: "approved", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
        end
      end

      sync_quotation_proposal!
      return
    end

    transaction do
      approval_steps.order(:level).each do |step|
        reset_attributes = { status: "waiting", actioned_at: nil }

        if step.proposal_create_step?
          reset_attributes[:status] = "approved"
          reset_attributes[:actioned_at] = Time.current
        end

        step.update!(reset_attributes)
      end

      next_pending_step = first_actionable_step

      if next_pending_step.present?
        next_pending_step.update!(status: "pending")
        update!(current_level: next_pending_step.level, status: "pending", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
        NotificationDispatcher.notify_approval_step(self, next_pending_step)
      else
        update!(current_level: nil, status: "approved", return_mode: nil, returned_by_level: nil, returned_to_level: nil)
      end
    end

    sync_quotation_proposal!
  end

  def return_target_options_for(step = current_step)
    return [] unless step

    if committee_parallel_flow?
      return [
        ReturnTargetOption.new(
          value: "employee",
          label: "Employee",
          submit_label: "Return To Employee",
          remark_label: "Return To Employee Remark",
          remark_placeholder: "Return to employee remark"
        )
      ]
    end

    return_level_targets_for(step).map do |candidate|
      ReturnTargetOption.new(
        value: "level:#{candidate.level}",
        label: "#{WorkflowLevelNaming.humanize_level_label(candidate.level)} - #{candidate.action_label}",
        submit_label: "Return To #{WorkflowLevelNaming.humanize_level_label(candidate.level)}",
        remark_label: "Return To #{WorkflowLevelNaming.humanize_level_label(candidate.level)} Remark",
        remark_placeholder: "Return to #{WorkflowLevelNaming.humanize_level_label(candidate.level)} remark"
      )
    end + [
      ReturnTargetOption.new(
        value: "employee",
        label: "Employee",
        submit_label: "Return To Employee",
        remark_label: "Return To Employee Remark",
        remark_placeholder: "Return to employee remark"
      )
    ]
  end

  def return_target_option_for(value, step = current_step)
    return_target_options_for(step).find { |option| option.value == value.to_s }
  end

  private

  def return_level_targets_for(step = current_step)
    return [] unless step

    approval_steps
      .where("level < ?", step.level)
      .order(:level)
      .reject(&:proposal_create_step?)
  end

  def syncable_step?(step)
    step.status.in?(%w[waiting pending]) && step.actioned_at.blank?
  end

  def approval_steps_snapshot_present?
    approval_steps.to_a.any?
  end

  def step_needs_update?(step, target_attributes)
    step.employee_master_id != target_attributes[:employee_master]&.id ||
      step.from_user_id != target_attributes[:from_user]&.id ||
      step.previous_action != target_attributes[:previous_action] ||
      step.current_action != target_attributes[:current_action]
  end

  def inferred_synced_step_status(level, initial_step:)
    return "approved" if initial_step
    return "returned" if status == "returned" && returned_by_level == level
    return "approved" if current_level.present? && level < current_level
    return "pending" if status == "pending" && current_level.present? && level == current_level
    return "approved" if status == "returned" && returned_by_level.present? && level < returned_by_level

    "waiting"
  end

  def inferred_trail_status_for(level)
    return "approved" if level == 1 && trail_initial_step?
    return "returned" if status == "returned" && returned_by_level == level
    return "waiting" if current_level.blank?
    return "approved" if level < current_level
    return "pending" if status == "pending" && level == current_level
    return "approved" if status == "returned" && returned_by_level.present? && level < returned_by_level

    "waiting"
  end

  def trail_initial_step?
    first_channel_step = approval_channel&.flow_steps&.first
    return false unless first_channel_step

    prev_act = first_channel_step.previous_action.to_s.strip
    curr_act = first_channel_step.current_action.to_s.strip
    creator_email = approvable.try(:user).try(:email).to_s.strip.downcase
    approver_email = first_channel_step.to_responsible_user&.email_id.to_s.strip.downcase

    ((prev_act == "NA" || prev_act.blank?) && curr_act == "Proposal Create") ||
      (creator_email.present? && approver_email == creator_email)
  end

  def sync_quotation_proposal!
    return unless approvable.is_a?(QuotationProposal)

    approvable.sync_committee_steps_from_approval_request!
    approvable.refresh_response_status!
  end
end
