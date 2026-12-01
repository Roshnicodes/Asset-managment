class ApprovalRequestBuilder
  DIRECT_VENDOR_REGISTRATION_APPROVER = "Senior Manager Finance".freeze

  def self.create_for!(record, form_name:)
    # A vendor registration has one approval: the Senior Manager Finance,
    # whoever sent it (maker or the vendor's own registration link). On PAPL
    # (VENDORS_BY_STAKEHOLDER) a stakeholder without its own Senior Manager
    # Finance keeps its approval channel, as before.
    if form_name == "Vendor Registration" && !stakeholder_channel_flow?(record)
      begin
        return create_direct_finance_for_vendor_invitation!(record)
      rescue ActiveRecord::RecordNotFound => error
        Rails.logger.warn("Vendor Registration approval not created for #{record.class.name} #{record.id}: #{error.message}")
        return nil
      end
    end

    approval_channel = approval_channel_for(record, form_name: form_name)
    return nil unless approval_channel

    channel_steps = approval_channel.flow_steps
    return nil if channel_steps.empty?

    approval_request = ApprovalRequest.create!(
      approval_channel: approval_channel,
      approvable: record,
      form_name: form_name,
      status: "pending",
      current_level: 1
    )

    creator_email = record.try(:user).try(:email).to_s.downcase

    channel_steps.each_with_index do |channel_step, index|
      prev_act = channel_step.previous_action.to_s.strip
      curr_act = channel_step.current_action.to_s.strip
      approver_email = channel_step.to_responsible_user.email_id.to_s.downcase
      
      # Step 1 is auto-approved if it's Proposal Create OR assigned to creator
      is_initial_step = index.zero? && (
        (prev_act == "NA" || prev_act.blank?) && curr_act == "Proposal Create" ||
        (approver_email == creator_email && !creator_email.blank?)
      )
      
      status = if is_initial_step
                 "approved"
               elsif index.zero?
                 "pending"
               elsif index == 1
                 first_step = channel_steps.first
                 fs_prev = first_step.previous_action.to_s.strip
                 fs_curr = first_step.current_action.to_s.strip
                 fs_approver = first_step.to_responsible_user.email_id.to_s.downcase
                 
                 fs_was_auto_approved = ((fs_prev == "NA" || fs_prev.blank?) && fs_curr == "Proposal Create") ||
                                       (fs_approver == creator_email && !creator_email.blank?)
                 
                 fs_was_auto_approved ? "pending" : "waiting"
               else
                 "waiting"
               end

      approval_request.approval_steps.create!(
        employee_master: channel_step.to_responsible_user,
        from_user: channel_step.try(:from_user),
        previous_action: channel_step.previous_action,
        current_action: channel_step.current_action,
        level: channel_step.step_number || index + 1,
        status: status,
        actioned_at: (status == "approved" ? Time.current : nil)
      )
    end

    notification_step = approval_request.approval_steps.find_by(status: "pending")
    if notification_step
      approval_request.update!(current_level: notification_step.level)
      NotificationDispatcher.notify_approval_step(approval_request, notification_step)
    end

    approval_request
  end

  def self.create_direct_finance_for_vendor_invitation!(record)
    return create_for!(record, form_name: "Vendor Registration") if stakeholder_channel_flow?(record)

    form_name = "Vendor Registration"
    approval_channel = approval_channel_for(record, form_name: form_name) || fallback_approval_channel_for(form_name: form_name)
    raise ActiveRecord::RecordNotFound, "No Vendor Registration approval channel found." unless approval_channel

    finance_approver = direct_vendor_registration_approver!(record)

    approval_request = ApprovalRequest.create!(
      approval_channel: approval_channel,
      approvable: record,
      form_name: form_name,
      status: "pending",
      current_level: 1
    )

    approval_step = approval_request.approval_steps.create!(
      employee_master: finance_approver,
      previous_action: "Vendor Registration Submitted",
      current_action: "Finance Approval",
      level: 1,
      status: "pending"
    )

    NotificationDispatcher.notify_approval_step(approval_request, approval_step)
    approval_request
  end

  # Stop dam / earthen dam agreement: one approval, by the COO, in My Approvals.
  # The steps are stored on the request, so any channel only labels it: an
  # "Agreement" channel when set up, else the quotation's own channel.
  def self.create_agreement_approval!(proposal_vendor)
    form_name = QuotationProposalVendor::AGREEMENT_FORM_NAME
    quotation_proposal = proposal_vendor.quotation_proposal
    coo = QuotationProposal.committee_member_with_designation("COO")
    raise ActiveRecord::RecordNotFound, "COO is not set up in Employee Master." unless coo

    approval_channel = approval_channel_for(quotation_proposal, form_name: form_name) ||
                       fallback_approval_channel_for(form_name: form_name) ||
                       quotation_proposal.approval_request&.approval_channel ||
                       approval_channel_for(quotation_proposal, form_name: "Quotation Request") ||
                       fallback_approval_channel_for(form_name: "Quotation Request")
    raise ActiveRecord::RecordNotFound, "No approval channel found for the agreement." unless approval_channel

    ApprovalRequest.transaction do
      approval_request = ApprovalRequest.create!(approval_channel: approval_channel, approvable: proposal_vendor,
                                                 form_name: form_name, status: "pending", current_level: 1)
      approval_step = approval_request.approval_steps.create!(employee_master: coo, previous_action: "Agreement Created",
                                                              current_action: "COO Approval", level: 1, status: "pending")
      NotificationDispatcher.notify_approval_step(approval_request, approval_step)
      approval_request
    end
  end

  def self.approval_channel_for(record, form_name:)
    stakeholder_category_id = record.try(:stakeholder_category_id)
    theme_ids = Array(record.try(:theme_ids).presence || record.try(:theme_id).presence).compact

    candidate_scope = ApprovalChannel
      .includes(:approval_channel_steps)
      .where(form_name: form_name)

    if stakeholder_category_id.present?
      candidate_scope = candidate_scope.where(stakeholder_category_id: [stakeholder_category_id, nil])
    end

    if theme_ids.any?
      candidate_scope = candidate_scope.where(theme_id: theme_ids + [nil])
    else
      theme_scoped_channels = candidate_scope.where(theme_id: nil)
      candidate_scope = theme_scoped_channels.exists? ? theme_scoped_channels : candidate_scope
    end

    candidate_channels = candidate_scope.to_a
    return nil if candidate_channels.empty?

    creator_employee = creator_employee_for(record)
    approval_channel = select_approval_channel(
      candidate_channels: candidate_channels,
      creator_employee: creator_employee,
      stakeholder_category_id: stakeholder_category_id,
      theme_ids: theme_ids
    )
    approval_channel
  end

  def self.creator_employee_for(record)
    user = record.try(:user)
    return unless user

    user.employee_master || EmployeeMaster.find_by("LOWER(email_id) = ?", user.email.to_s.downcase)
  end

  def self.select_approval_channel(candidate_channels:, creator_employee:, stakeholder_category_id:, theme_ids:)
    usable_channels = candidate_channels.select { |channel| channel.flow_steps.any? }
    return nil if usable_channels.empty?

    usable_channels.max_by do |channel|
      first_step = channel.flow_steps.first

      [
        exact_theme_score(channel, theme_ids),
        exact_stakeholder_score(channel, stakeholder_category_id),
        creator_match_score(first_step, creator_employee),
        channel.flow_steps.size,
        channel.id
      ]
    end
  end

  def self.creator_match_score(first_step, creator_employee)
    return 0 unless first_step && creator_employee

    from_user_id = first_step.try(:from_user_id) || first_step.try(:from_user)&.id
    to_user_id = first_step.try(:to_responsible_user_id) || first_step.try(:to_responsible_user)&.id

    from_match = from_user_id.to_i == creator_employee.id ? 2 : 0
    to_match = to_user_id.to_i == creator_employee.id ? 1 : 0
    from_match + to_match
  end

  def self.exact_stakeholder_score(channel, stakeholder_category_id)
    return 0 if stakeholder_category_id.blank?
    return 2 if channel.stakeholder_category_id == stakeholder_category_id
    return 1 if channel.stakeholder_category_id.nil?

    0
  end

  def self.exact_theme_score(channel, theme_ids)
    return 1 if channel.theme_id.nil?
    return 3 if theme_ids.include?(channel.theme_id)

    0
  end

  def self.fallback_approval_channel_for(form_name:)
    ApprovalChannel
      .includes(:approval_channel_steps)
      .where(form_name: form_name)
      .detect { |channel| channel.flow_steps.any? }
  end

  # PAPL only: the vendor's stakeholder has no Senior Manager Finance of its
  # own, so its registration follows the approval channel.
  def self.stakeholder_channel_flow?(record)
    VendorRegistration.by_stakeholder? && record.try(:stakeholder_category_id).present? &&
      finance_candidates(record).empty?
  end

  # Senior Manager Finance employees; on PAPL (VENDORS_BY_STAKEHOLDER) only
  # those of the vendor's stakeholder. On ASA every one, as before.
  def self.finance_candidates(record = nil)
    role = DIRECT_VENDOR_REGISTRATION_APPROVER.downcase
    scope = EmployeeMaster.where(
      "LOWER(designation) = :role OR LOWER(name) = :role OR LOWER(designation) LIKE :role_like OR LOWER(name) LIKE :role_like",
      role: role,
      role_like: "%#{role}%"
    )
    stakeholder_id = record.try(:stakeholder_category_id)
    scope = scope.where(stakeholder_category_id: stakeholder_id) if VendorRegistration.by_stakeholder? && stakeholder_id.present?
    scope.to_a
  end

  def self.direct_vendor_registration_approver!(record = nil)
    role = DIRECT_VENDOR_REGISTRATION_APPROVER.downcase
    candidates = finance_candidates(record)

    approver = candidates.min_by do |employee|
      designation = employee.designation.to_s.strip.downcase
      name = employee.name.to_s.strip.downcase

      [
        designation == role ? 0 : 1,
        name == role ? 0 : 1,
        employee.id
      ]
    end

    raise ActiveRecord::RecordNotFound, "#{DIRECT_VENDOR_REGISTRATION_APPROVER} employee master not found." unless approver

    approver
  end
end
