class QuotationProposalsController < ApplicationController
  rescue_from ActiveRecord::RecordNotFound, with: :handle_quotation_not_found

  before_action :set_quotation_proposal, only: %i[
    show edit update destroy approve_committee return_committee thematic_head_decision
    send_to_vendors score_vendor score_vendors select_vendor purchase_order send_purchase_order update_purchase_order_reply goods_receive update_goods_receive reuse physical_quotation
    send_vendor_registration_link agreement save_agreement submit_agreement upload_signed_agreement
    new_invoice_request_assets create_invoice_request_assets review_invoice_request assign_payment_references purchase_order_print quotation_print comparison_print
  ]
  before_action :ensure_quotation_owner_access!, only: %i[edit update destroy send_vendor_registration_link save_agreement submit_agreement upload_signed_agreement purchase_order purchase_order_print send_purchase_order goods_receive update_goods_receive new_invoice_request_assets create_invoice_request_assets review_invoice_request reuse physical_quotation]
  before_action :ensure_quotation_owner_access!, only: %i[assign_payment_references]
  before_action :ensure_quotation_change_allowed!, only: %i[edit update]
  before_action :authorize_quotation_form_access!, only: %i[index new create edit update destroy send_for_approval reuse physical_quotation]
  before_action :authorize_vendor_dispatch!, only: %i[send_to_vendors]
  before_action :authorize_quotation_list_access!, only: %i[list]
  before_action :authorize_payment_advice_access!, only: %i[payment_advice update_payment_advice]
  before_action :authorize_quotation_view_access!, only: %i[show approve_committee return_committee quotation_print comparison_print]
  before_action :authorize_committee_comparison_access!, only: %i[score_vendor score_vendors select_vendor]
  before_action :authorize_thematic_head!, only: %i[thematic_head_decision]
  # The maker, an admin, and the COO it was sent to for approval may open it.
  before_action :ensure_agreement_view_access!, only: %i[agreement]

  def index
    @quotation_proposals = own_quotation_scope.order(created_at: :desc)
  end

  def list
    sync_quotation_approval_requests!
    actor_ids = current_approval_employee_ids

    if admin_user?
      @quotation_proposals = quotation_scope.distinct.order(created_at: :desc)
    else
      own_ids = own_quotation_scope.select(:id)
      involved_ids = if actor_ids.any?
        QuotationProposal.joins(approval_request: :approval_steps)
          .where(approval_steps: { employee_master_id: actor_ids, status: ApprovalStep::REACHED_STATUSES })
          .select(:id)
      else
        QuotationProposal.none.select(:id)
      end
      committee_ids = if actor_ids.any?
        committee_scope = QuotationProposal.joins(:committee_steps).where(quotation_proposal_committee_steps: { employee_master_id: actor_ids })
        committee_scope.where(quotation_proposal_committee_steps: { status: ApprovalStep::REACHED_STATUSES })
          .or(committee_scope.where.not(sent_to_vendors_at: nil))
          .select(:id)
      else
        QuotationProposal.none.select(:id)
      end

      thematic_head_ids = if actor_ids.any?
        QuotationProposal.where(thematic_head_id: actor_ids).where.not(thematic_head_requested_at: nil).select(:id)
      else
        QuotationProposal.none.select(:id)
      end

      @quotation_proposals = quotation_scope.where(id: own_ids)
        .or(quotation_scope.where(id: involved_ids))
        .or(quotation_scope.where(id: committee_ids))
        .or(quotation_scope.where(id: thematic_head_ids))
        .distinct
        .order(created_at: :desc)
    end

  end

  def payment_advice
    @payment_advice_requests = QuotationProposalVendorInvoiceRequest
      .includes(
        :payment_reference_marked_by,
        :payment_advice_updated_by,
        { vendor_invoices_attachments: :blob },
        quotation_proposal_vendor: [:vendor_registration, :quotation_proposal]
      )
      .where.not(pdo_no: [nil, ""])
      .where.not(rfp_no: [nil, ""])
      .where.not(rfp_created_on: nil)
      .where(payment_advice_sent_at: nil)
      .order(payment_reference_marked_at: :desc, updated_at: :desc)
  end

  def show
    @quotation_proposal.approval_request&.ensure_channel_steps_synced!
    @quotation_proposal.adopt_registered_selected_vendor! if @quotation_proposal.selected_vendor_registration&.provisional?
    if @quotation_proposal.vendor_responses_received? && @quotation_proposal.all_max_rates_present?
      @quotation_proposal.sync_vendor_rankings_and_selection!
      @quotation_proposal.reload
    end
    @current_scoring_employee = approval_actor_for(@quotation_proposal)
    @committee_scoring_allowed = committee_scoring_allowed_for?(@quotation_proposal)
    @committee_score_members = @quotation_proposal.committee_steps.includes(:employee_master).map(&:employee_master).compact
    @committee_member_count = @committee_score_members.size
    if @quotation_proposal.awaiting_thematic_head_decision? && @quotation_proposal.thematic_head?(current_approval_employee_ids)
      maker_employee_id = @quotation_proposal.user&.employee_master&.id
      @thematic_head_committee_candidates = EmployeeMaster.where.not(id: maker_employee_id).order(:name)
      @thematic_head_policy_members = {
        2 => [@quotation_proposal.committee_policy_member_label(2), @quotation_proposal.committee_policy_member(2)],
        3 => [@quotation_proposal.committee_policy_member_label(3), @quotation_proposal.committee_policy_member(3)]
      }
    end
    @selected_vendor_response = QuotationProposalVendor
      .includes(
        :vendor_registration,
        :purchase_order_authorized_by,
        :purchase_order_reply_updated_by,
        purchase_order_activities: :employee_master,
        invoice_requests: [:maker_reviewed_by, :payment_reference_marked_by, :payment_advice_updated_by, { assets: :product }, { vendor_invoices_attachments: :blob }]
      )
      .find_by(
        quotation_proposal_id: @quotation_proposal.id,
        vendor_registration_id: @quotation_proposal.selected_vendor_registration_id
      )
  end

  def new
    @quotation_proposal = QuotationProposal.new(
      proposal_end_date: Date.current + 7.days,
      workflow_status: "committee_pending",
      procurement_amount_bucket: "above_10k"
    )
    @quotation_proposal.quotation_proposal_items.build
    build_committee_steps(@quotation_proposal)
    @selected_vendor_selection_criterion_ids = @quotation_proposal.selected_vendor_selection_criterion_ids
    load_form_collections
  end

  def edit
    @quotation_proposal.quotation_proposal_items.build if @quotation_proposal.quotation_proposal_items.empty?
    build_committee_steps(@quotation_proposal)
    @selected_vendor_selection_criterion_ids = @quotation_proposal.selected_vendor_selection_criterion_ids
    load_form_collections
  end

  def create
    attrs = quotation_proposal_params.to_h.deep_dup
    item_attributes = raw_quotation_item_attributes
    selected_criteria_ids = extract_vendor_selection_criterion_ids!(attrs)
    attrs.delete("quotation_proposal_items_attributes")
    attrs.delete(:quotation_proposal_items_attributes)
    drop_committee_rows_for_thematic_head!(attrs, nil)
    unregistered_error = merge_unregistered_vendors!(attrs, nil)

    @quotation_proposal = QuotationProposal.new(attrs)
    @quotation_proposal.user = current_user
    # Requests created from now on follow the vendor-count rule.
    @quotation_proposal.vendor_rule_enforced = true
    build_quotation_items(@quotation_proposal, item_attributes)
    @selected_vendor_selection_criterion_ids = selected_criteria_ids

    @quotation_proposal.errors.add(:base, unregistered_error) if unregistered_error
    if unregistered_error.nil? && persist_quotation_proposal_with_criteria(@quotation_proposal, selected_criteria_ids)
      attach_unregistered_vendor_scans!(@quotation_proposal)
      @quotation_proposal.refresh_response_status!
      redirect_to quotation_proposal_path(@quotation_proposal), notice: "Quotation proposal saved successfully."
    else
      undo_unregistered_vendors_for_new!(@quotation_proposal)
      build_committee_steps(@quotation_proposal)
      load_form_collections
      render :new, status: :unprocessable_entity
    end
  end

  def update
    attrs = quotation_proposal_params.to_h.deep_dup
    item_attributes = raw_quotation_item_attributes
    selected_criteria_ids = extract_vendor_selection_criterion_ids!(attrs)
    attrs.delete("quotation_proposal_items_attributes")
    attrs.delete(:quotation_proposal_items_attributes)
    drop_committee_rows_for_thematic_head!(attrs, @quotation_proposal)
    unregistered_error = merge_unregistered_vendors!(attrs, @quotation_proposal)
    approval_needs_restart = @quotation_proposal.approval_request&.status.in?(%w[pending returned])
    previous_thematic_head_id = @quotation_proposal.thematic_head_id
    @selected_vendor_selection_criterion_ids = selected_criteria_ids

    # An admin may correct an approved proposal, but the committee that already
    # approved it and the approval route stay exactly as they were.
    if @quotation_proposal.approval_locked?
      %w[committee_steps_attributes committee_approval_required].each do |key|
        attrs.delete(key)
        attrs.delete(key.to_sym)
      end
    end

    updated = unregistered_error.nil? && update_quotation_proposal_with_criteria(@quotation_proposal, attrs, item_attributes, selected_criteria_ids)
    @quotation_proposal.errors.add(:base, unregistered_error) if unregistered_error

    if updated
      attach_unregistered_vendor_scans!(@quotation_proposal)
      if @quotation_proposal.awaiting_thematic_head_decision? && @quotation_proposal.thematic_head_id != previous_thematic_head_id
        NotificationDispatcher.notify_thematic_head_decision_requested(@quotation_proposal)
      end

      if approval_needs_restart && @quotation_proposal.committee_approval_required?
        @quotation_proposal.rebuild_approval_request_steps!
        NotificationDispatcher.notify_pending_approval_steps(@quotation_proposal.approval_request)
      end

      notice_message = if approval_needs_restart && @quotation_proposal.committee_approval_required?
        "Quotation proposal updated and sent back for approval."
      else
        "Quotation proposal updated successfully."
      end

      redirect_to quotation_proposal_path(@quotation_proposal), notice: notice_message, status: :see_other
    else
      build_committee_steps(@quotation_proposal)
      load_form_collections
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @quotation_proposal.destroy!
    redirect_to quotation_proposals_path, notice: "Quotation proposal deleted successfully.", status: :see_other
  end

  # Up to 50K the selected vendor may be unregistered: send it the vendor
  # registration link (its quotation stays linked to the same vendor record).
  def send_vendor_registration_link
    # Registered meanwhile (the maker filled the vendor registration with the
    # same mobile): use that registration and send no link.
    if @quotation_proposal.adopt_registered_selected_vendor!
      vendor = @quotation_proposal.reload.selected_vendor_registration
      message = vendor.registration_approved? ? "is already registered and approved." : "is already registered; waiting for Finance approval."
      redirect_to quotation_proposal_path(@quotation_proposal), notice: "#{vendor.display_name} #{message} No registration link was sent."
      return
    end

    vendor = @quotation_proposal.selected_vendor_registration
    unless vendor.present? && @quotation_proposal.selected_vendor_needs_registration_link?
      notice = if vendor.present? && @quotation_proposal.selected_vendor_registration_pending?
        "#{vendor.display_name} has already registered; the registration is waiting for Finance approval. No link was sent."
      else
        "The selected vendor is already registered."
      end
      redirect_to quotation_proposal_path(@quotation_proposal), notice: notice
      return
    end

    invitation = VendorRegistrationInvitation.where(vendor_registration: vendor).order(:created_at).last ||
      VendorRegistrationInvitation.create!(mobile_no: vendor.mobile_no, vendor_registration: vendor, user: current_user,
                                           stakeholder_category_id: vendor.stakeholder_category_id, status: "draft")
    invitation.send_registration_link!
    redirect_to quotation_proposal_path(@quotation_proposal),
                notice: "Registration link sent to #{vendor.display_name} (#{vendor.mobile_no}). The purchase order opens once Finance approves the registration."
  rescue VendorRegistrationInvitation::SmsDeliveryError, ActiveRecord::RecordInvalid => error
    redirect_to quotation_proposal_path(@quotation_proposal), alert: "Registration link could not be sent: #{error.message}"
  end

  def physical_quotation
    unless @quotation_proposal.committee_completed?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee approval is required before recording a physical quotation."
      return
    end

    proposal_vendor = @quotation_proposal.quotation_proposal_vendors.find_by(id: params[:proposal_vendor_id])
    if proposal_vendor.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Please select a vendor before recording a physical quotation."
      return
    end

    @quotation_proposal.update!(sent_to_vendors_at: Time.current) if @quotation_proposal.sent_to_vendors_at.blank?
    proposal_vendor.ensure_qr_token!
    redirect_to quotation_vendor_qr_path(proposal_vendor.qr_token, direct_access: 1, physical_entry: 1, verified: 1)
  end

  def reuse
    if @quotation_proposal.selected_vendor_registration_pending?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "The selected vendor must complete the vendor registration before this quotation can be reused."
      return
    end

    unless @quotation_proposal.quotation_currently_usable?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "This quotation is no longer valid for reuse."
      return
    end

    if request.post?
      reused_proposal = build_reused_purchase_order!(@quotation_proposal, params.fetch(:quantities, {}).to_unsafe_h)
      redirect_to purchase_order_quotation_proposal_path(reused_proposal), notice: "Quotation rates were reused and a purchase order draft is ready."
    else
      @reuse_vendor = selected_vendor_response_for(@quotation_proposal)
    end
  rescue ArgumentError, ActiveRecord::RecordInvalid => error
    redirect_to reuse_quotation_proposal_path(@quotation_proposal), alert: error.message
  end

  def send_for_approval
    proposal_ids = if params[:id].present?
      [params[:id]]
    else
      Array(params[:quotation_proposal_ids]).reject(&:blank?)
    end

    if proposal_ids.blank?
      redirect_to list_quotation_proposals_path, alert: "No quotation proposals were selected."
      return
    end

    sent_count = 0
    failed_count = 0
    head_count = 0

    QuotationProposal.where(id: proposal_ids).find_each do |quotation_proposal|
      next unless quotation_proposal.user_id == current_user.id

      # The Thematic Head decides the route before any committee or vendor step.
      if quotation_proposal.thematic_head_decision_required?
        unless quotation_proposal.awaiting_thematic_head_decision?
          quotation_proposal.request_thematic_head_decision!
          NotificationDispatcher.notify_thematic_head_decision_requested(quotation_proposal)
        end
        head_count += 1
        next
      end

      if start_quotation_approval_request!(quotation_proposal)
        sent_count += 1
      else
        failed_count += 1
      end
    end

    redirect_target = params[:id].present? ? quotation_proposal_path(params[:id]) : list_quotation_proposals_path

    if head_count.positive? && sent_count.zero? && failed_count.zero?
      redirect_to redirect_target, notice: "Quotation proposal sent to the Thematic Head to decide whether committee approval is required."
      return
    end

    if sent_count.positive? && failed_count.zero?
      redirect_to redirect_target, notice: "Quotation proposal approval started successfully."
    elsif sent_count.positive?
      redirect_to redirect_target, alert: "#{sent_count} quotation proposal(s) sent for approval, but #{failed_count} could not be mapped to a valid approval channel."
    else
      redirect_to redirect_target, alert: "No approval request was created. Please check the quotation approval channel mapping."
    end
  end

  def thematic_head_decision
    unless @quotation_proposal.awaiting_thematic_head_decision?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "This quotation is not waiting for a Thematic Head decision."
      return
    end

    decision = params[:decision].to_s
    unless decision.in?(QuotationProposal::THEMATIC_HEAD_DECISIONS)
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Please choose With Committee or Without Committee."
      return
    end

    @quotation_proposal.record_thematic_head_decision!(decision, first_member_id: params[:first_member_id])
    NotificationDispatcher.notify_thematic_head_decided(@quotation_proposal)

    if decision == "committee"
      if start_quotation_approval_request!(@quotation_proposal)
        redirect_to quotation_proposal_path(@quotation_proposal), notice: "Sent to the committee for approval."
      else
        redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee approval could not be started. Please check the committee members."
      end
      return
    end

    # Without Committee: no approval before sending; the quotation link goes
    # to the vendors right away and the committee scores the responses later.
    @quotation_proposal.send_to_vendors!
    notice = if @quotation_proposal.below_10k?
      "Without Committee selected. The maker can now fill the direct quotation form. The committee will review the response."
    else
      "Without Committee selected. The quotation link has been sent to the vendors. The committee will review their responses."
    end
    redirect_to quotation_proposal_path(@quotation_proposal), notice: notice
  rescue ArgumentError => error
    redirect_to quotation_proposal_path(@quotation_proposal), alert: error.message
  rescue QuotationProposal::VendorDispatchError => error
    redirect_to quotation_proposal_path(@quotation_proposal),
                alert: "Without Committee saved, but the vendor SMS failed: #{error.message} Use Send To Vendor to try again."
  end

  def approve_committee
    actor_employee = approval_actor_for(@quotation_proposal)
    approved_step, _next_step = @quotation_proposal.approve_committee_step!(employee: actor_employee, remark: params[:remark].presence)
    if @quotation_proposal.committee_completed?
      NotificationDispatcher.notify_quotation_committee_completed(@quotation_proposal, actor: actor_employee, remark: params[:remark].presence)
    end
    redirect_to quotation_proposal_path(@quotation_proposal), notice: "Committee approval has been saved."
  rescue ActiveRecord::RecordNotFound
    redirect_to quotation_proposal_path(@quotation_proposal), alert: "No pending committee approval was found for your login."
  end

  def return_committee
    remark = params[:remark].to_s.strip
    if remark.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "A remark is required to return this quotation."
      return
    end

    actor_employee = approval_actor_for(@quotation_proposal)
    @quotation_proposal.return_committee_step!(employee: actor_employee, remark: remark)
    NotificationDispatcher.notify_quotation_committee_returned(@quotation_proposal, actor: actor_employee, remark: remark)
    redirect_to quotation_proposal_path(@quotation_proposal), notice: "The quotation has been returned by the committee."
  rescue ActiveRecord::RecordNotFound
    redirect_to quotation_proposal_path(@quotation_proposal), alert: "No pending committee approval was found for your login."
  end

  def send_to_vendors
    unless @quotation_proposal.committee_completed?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "All committee approvals must be completed before sending this quotation to vendors."
      return
    end

    @quotation_proposal.send_to_vendors!

    if @quotation_proposal.below_10k?
      proposal_vendor = @quotation_proposal.quotation_proposal_vendors.order(:id).first
      if proposal_vendor.present?
        redirect_to quotation_vendor_qr_path(proposal_vendor.qr_token, verified: 1, direct_access: 1), notice: "Direct quotation form is ready. Please fill the response details."
      else
        redirect_to quotation_proposal_path(@quotation_proposal), alert: "No vendor is available for direct response."
      end
    else
      message = "The quotation request has been sent to the selected vendors."
      case @quotation_proposal.maker_link_copy_status
      when :sent
        redirect_to quotation_proposal_path(@quotation_proposal), notice: "#{message} A copy of each vendor link was also sent to the maker's mobile number."
      when :partial, :failed
        redirect_to quotation_proposal_path(@quotation_proposal), alert: "#{message} Some link copies to the maker's mobile number could not be sent."
      when :no_mobile
        redirect_to quotation_proposal_path(@quotation_proposal), alert: "#{message} No copy was sent to the maker because the maker's mobile number is missing in Employee Master."
      else
        redirect_to quotation_proposal_path(@quotation_proposal), notice: message
      end
    end
  rescue QuotationProposal::VendorDispatchError => error
    redirect_to quotation_proposal_path(@quotation_proposal), alert: error.message
  end

  def purchase_order
    load_purchase_order_context!
    return if performed?

    # Stop dam / earthen dam works get an agreement instead of a purchase
    # order; a PO already sent before this rule stays as it is.
    if agreement_flow_for?(@selected_proposal_vendor)
      flash.keep
      redirect_to agreement_quotation_proposal_path(@quotation_proposal)
    end
  end

  # Standard ASA contract agreement for stop dam / earthen dam works, filled
  # from the approved quotation, the selected vendor's rates and the work site,
  # time and EMD the maker saves here. It goes to the COO for approval; once
  # approved, the maker uploads the copy signed by ASA and sends it to the
  # vendor, who accepts it like a purchase order.
  def agreement
    unless @quotation_proposal.agreement_mode?
      redirect_to purchase_order_quotation_proposal_path(@quotation_proposal)
      return
    end

    load_purchase_order_context!
    return if performed?

    @agreement_number = @purchase_order_number.sub(%r{/(PO|WO)/}, "/AGR/")
    @agreement_details = @selected_proposal_vendor.agreement_document_details
    @agreement_maker_view = admin_user? || @quotation_proposal.user_id == current_user.id
    render :agreement, layout: "print"
  end

  def save_agreement
    return unless load_agreement_context!

    unless @selected_proposal_vendor.agreement_editable?
      redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: "The agreement can no longer be changed (it is with the COO, approved or sent to the vendor)."
      return
    end

    details = params.fetch(:agreement, {}).permit(*QuotationProposalVendor::AGREEMENT_DETAIL_KEYS).to_h
                    .transform_values { |value| value.to_s.strip }
    @selected_proposal_vendor.update!(agreement_details: @selected_proposal_vendor.agreement_details.to_h.merge(details))
    redirect_to agreement_quotation_proposal_path(@quotation_proposal), notice: "Agreement details saved."
  end

  def submit_agreement
    return unless load_agreement_context!

    unless @selected_proposal_vendor.agreement_editable?
      redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: "The agreement is already with the COO or approved."
      return
    end

    missing = @selected_proposal_vendor.missing_agreement_details
    if missing.any?
      redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: "Fill and save #{missing.to_sentence} before sending the agreement for approval."
      return
    end

    # The agreement is dated the day it goes for approval.
    @selected_proposal_vendor.update!(agreement_details: @selected_proposal_vendor.agreement_details.to_h.merge("agreement_date" => Date.current.iso8601))
    ApprovalRequestBuilder.create_agreement_approval!(@selected_proposal_vendor)
    @selected_proposal_vendor.add_purchase_order_activity!(
      action_type: "agreement_sent_for_approval", actor_name: actor_display_name, actor_role: actor_role_label,
      note: "Agreement sent to the COO for approval.", employee_master: approval_actor_for(@quotation_proposal),
      user: current_user, occurred_at: Time.current
    )
    redirect_to agreement_quotation_proposal_path(@quotation_proposal), notice: "Agreement sent to the COO for approval."
  rescue ActiveRecord::RecordNotFound => error
    redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: error.message
  end

  def upload_signed_agreement
    return unless load_agreement_context!

    file = params[:signed_agreement]
    if !@selected_proposal_vendor.agreement_approved?
      alert = "Upload the signed copy after the COO approves the agreement."
    elsif @selected_proposal_vendor.purchase_order_status == "accepted"
      alert = "The vendor has already accepted the agreement."
    elsif !file.respond_to?(:original_filename)
      alert = "Choose the scan of the agreement signed by ASA."
    elsif !(file.content_type.to_s == "application/pdf" || file.content_type.to_s.start_with?("image/"))
      alert = "Upload the signed agreement as a PDF or an image."
    end
    if alert
      redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: alert
      return
    end

    @selected_proposal_vendor.signed_agreement.attach(file)
    @selected_proposal_vendor.add_purchase_order_activity!(
      action_type: "signed_agreement_uploaded", actor_name: actor_display_name, actor_role: actor_role_label,
      note: "Agreement signed by ASA uploaded (#{file.original_filename}).", employee_master: approval_actor_for(@quotation_proposal),
      user: current_user, occurred_at: Time.current
    )
    redirect_to agreement_quotation_proposal_path(@quotation_proposal), notice: "Signed agreement uploaded. You can now send it to the vendor."
  end

  def purchase_order_print
    load_purchase_order_context!
    return if performed?

    render :purchase_order_print, layout: "print"
  end

  def quotation_print
    render :quotation_print, layout: "print"
  end

  def comparison_print
    unless @quotation_proposal.vendor_responses_received? && @quotation_proposal.all_max_rates_present?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee comparison print is available after vendor responses and max rates are complete."
      return
    end

    @comparison_vendors = QuotationProposalVendor
      .where(quotation_proposal_id: @quotation_proposal.id)
      .includes(:vendor_registration, committee_member_scores: :employee_master, committee_criteria_scores: :quotation_proposal_criteria_selection, vendor_items: { quotation_proposal_item: :unit })
    @responded_vendors = @comparison_vendors.select(&:response_submitted?)
    @selected_criteria_selections = @quotation_proposal.criteria_selections.to_a
    @committee_score_members = @quotation_proposal.committee_steps.includes(:employee_master).map(&:employee_master).compact

    render :comparison_print, layout: "print"
  end

  def goods_receive
    load_goods_receive_context!
  end

  def send_purchase_order
    load_purchase_order_context!
    return if performed?
    was_sent_before = @selected_proposal_vendor.purchase_order_sent_at.present?
    due_date = parse_purchase_order_due_date
    locked_authorized_by = @selected_proposal_vendor.purchase_order_authorized_by if was_sent_before

    # Stop dam / earthen dam: the agreement goes to the vendor only after the
    # COO approved it and the copy signed by ASA is uploaded.
    agreement = agreement_flow_for?(@selected_proposal_vendor)
    if agreement
      agreement_alert = if !@selected_proposal_vendor.agreement_approved?
        "The agreement must be approved by the COO before it is sent to the vendor."
      elsif !@selected_proposal_vendor.signed_agreement.attached?
        "Upload the agreement signed by ASA before sending it to the vendor."
      end
      if agreement_alert
        redirect_to agreement_quotation_proposal_path(@quotation_proposal), alert: agreement_alert
        return
      end
      @authorized_by = @selected_proposal_vendor.agreement_approval_request.approval_steps.first&.employee_master || @authorized_by
    end

    if @selected_proposal_vendor.vendor_registration.mobile_no.blank?
      redirect_to purchase_order_quotation_proposal_path(@quotation_proposal, authorized_by_id: @authorized_by&.id), alert: "Selected vendor does not have a registered mobile number."
      return
    end

    if due_date.blank?
      redirect_to purchase_order_quotation_proposal_path(@quotation_proposal, authorized_by_id: @authorized_by&.id), alert: "Please add the purchase order last date before sending."
      return
    end

    @selected_proposal_vendor.ensure_po_token!
    dispatch = @selected_proposal_vendor.dispatch_record!
    sent = QuotationVendorSmsGateway.send_purchase_order_link(dispatch, @selected_proposal_vendor)

    unless sent
      redirect_to purchase_order_quotation_proposal_path(@quotation_proposal, authorized_by_id: @authorized_by&.id), alert: sms_delivery_failure_alert("Purchase order SMS could not be delivered. Please verify the SMS setup and try again.")
      return
    end

    @selected_proposal_vendor.update!(
      purchase_order_authorized_by: locked_authorized_by || @authorized_by,
      purchase_order_status: "sent",
      purchase_order_due_date: due_date,
      purchase_order_sent_at: Time.current,
      purchase_order_actioned_at: nil,
      purchase_order_remark: nil
    )
    @selected_proposal_vendor.add_purchase_order_activity!(
      action_type: was_sent_before ? "resent_to_vendor" : "sent_to_vendor",
      actor_name: actor_display_name,
      actor_role: actor_role_label,
      note: "#{@quotation_proposal.order_document_label} sent to vendor mobile number #{@selected_proposal_vendor.vendor_registration.mobile_no}. Last response date: #{due_date.strftime("%d-%m-%Y")}.",
      employee_master: approval_actor_for(@quotation_proposal),
      user: current_user,
      occurred_at: Time.current
    )
    NotificationDispatcher.notify_purchase_order_sent(@quotation_proposal, @selected_proposal_vendor)
    redirect_to purchase_order_quotation_proposal_path(@quotation_proposal, authorized_by_id: @authorized_by&.id),
                notice: "#{@quotation_proposal.order_document_label} link has been sent to the selected vendor."
  end

  def update_purchase_order_reply
    proposal_vendor = @quotation_proposal.quotation_proposal_vendors.find(params[:proposal_vendor_id])
    unless current_user == @quotation_proposal.user || @quotation_proposal.committee_user?(current_user)
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only maker or committee members can update the purchase order reply."
      return
    end

    reply_text = params[:purchase_order_reply].to_s.strip
    if reply_text.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Reply cannot be blank."
      return
    end

    actor_employee = approval_actor_for(@quotation_proposal)
    proposal_vendor.update!(
      purchase_order_reply: reply_text,
      purchase_order_reply_updated_at: Time.current,
      purchase_order_reply_updated_by: actor_employee
    )
    proposal_vendor.add_purchase_order_activity!(
      action_type: "reply_updated",
      actor_name: actor_display_name,
      actor_role: actor_role_label,
      note: reply_text,
      employee_master: actor_employee,
      user: current_user,
      occurred_at: Time.current
    )

    NotificationDispatcher.notify_purchase_order_reply_updated(@quotation_proposal, proposal_vendor, actor_name: actor_display_name)
    redirect_to quotation_proposal_path(@quotation_proposal), notice: "Purchase order reply has been updated."
  end

  def update_goods_receive
    load_goods_receive_context!
    return if performed?

    item_params = params.fetch(:goods_receive_items, {}).permit!.to_h
    invoice_hard_copy_received = parse_boolean_param(params[:invoice_hard_copy_received])
    received_batch_items = []

    QuotationProposalVendorItem.transaction do
      @goods_receive_vendor.vendor_items.each do |vendor_item|
        raw_item_params = item_params[vendor_item.id.to_s]
        next if raw_item_params.blank?

        goods_received_value = parse_boolean_param(raw_item_params["goods_received"])
        fixed_asset_value = parse_boolean_param(raw_item_params["fixed_asset"])
        receive_now_quantity = raw_item_params["receive_now_quantity"].to_d

        if goods_received_value == true
          if receive_now_quantity <= 0
            raise ActiveRecord::RecordInvalid.new(vendor_item), "Receive now quantity must be greater than zero when goods receive is Yes."
          end

          if receive_now_quantity > vendor_item.pending_quantity
            raise ActiveRecord::RecordInvalid.new(vendor_item), "Receive now quantity cannot be greater than pending quantity."
          end
        else
          receive_now_quantity = 0.to_d
        end

        if receive_now_quantity.positive?
          received_batch_items << build_received_batch_item(vendor_item, receive_now_quantity, fixed_asset_value)
        end

        updated_received_quantity = vendor_item.received_quantity.to_d + receive_now_quantity
        completed_receive = updated_received_quantity >= vendor_item.quantity.to_d

        vendor_item.update!(
          received_quantity: updated_received_quantity,
          goods_received: completed_receive,
          fixed_asset: updated_received_quantity.positive? ? fixed_asset_value : nil,
          last_goods_received_at: receive_now_quantity.positive? ? Time.current : vendor_item.last_goods_received_at
        )
      end
    end

    invoice_request = nil
    invoice_request_notice = nil
    if received_batch_items.any?
      invoice_request_attrs = {
        item_snapshot: received_batch_items,
        requested_at: Time.current,
        status: "pending_invoice"
      }
      if QuotationProposalVendorInvoiceRequest.column_names.include?("invoice_hard_copy_received")
        invoice_request_attrs[:invoice_hard_copy_received] = invoice_hard_copy_received
      end

      invoice_request = @goods_receive_vendor.invoice_requests.create!(invoice_request_attrs)
      invoice_request.ensure_request_token!

      @goods_receive_vendor.add_purchase_order_activity!(
        action_type: "goods_receive_invoice_requested",
        actor_name: actor_display_name,
        actor_role: actor_role_label,
        note: goods_receive_invoice_note_for(received_batch_items),
        employee_master: approval_actor_for(@quotation_proposal),
        user: current_user,
        occurred_at: invoice_request.requested_at
      )

      dispatch = @goods_receive_vendor.dispatch_record!
      sms_sent = QuotationVendorSmsGateway.send_goods_receive_invoice_link(dispatch, invoice_request)
      if sms_sent
        NotificationDispatcher.notify_goods_receive_invoice_requested(@quotation_proposal, @goods_receive_vendor, invoice_request)
        invoice_request_notice = " Invoice upload link has been sent to the vendor mobile number."
      else
        invoice_request_notice = " Goods receive saved, but #{sms_delivery_failure_alert("invoice upload SMS could not be delivered.")}"
      end
    end

    refreshed_items = @goods_receive_vendor.vendor_items.includes(:quotation_proposal_item).sort_by(&:quotation_proposal_item_id)
    payload = {
      notice: "Goods receive details have been submitted successfully.#{invoice_request_notice}",
      items: refreshed_items.map do |vendor_item|
        {
          id: vendor_item.id,
          ordered_quantity: vendor_item.quantity.to_s,
          received_quantity: vendor_item.received_quantity.to_s,
          pending_quantity: vendor_item.pending_quantity.to_s,
          goods_received: vendor_item.goods_received,
          fixed_asset: vendor_item.fixed_asset,
          fully_received: vendor_item.fully_received?,
          partially_received: vendor_item.partially_received?,
          last_goods_received_at: vendor_item.last_goods_received_at&.strftime("%d-%m-%Y %H:%M")
        }
      end,
      invoice_request: invoice_request.present? ? {
        id: invoice_request.id,
        status: invoice_request.status.to_s.humanize,
        requested_at: invoice_request.requested_at&.strftime("%d-%m-%Y %H:%M"),
        invoice_hard_copy_received: invoice_request.invoice_hard_copy_received?,
        items_label: received_batch_items.map { |item| "#{item[:item_name]} (#{item[:received_quantity]})" }.join(", ")
      } : nil
    }

    respond_to do |format|
      format.html { redirect_to goods_receive_quotation_proposal_path(@quotation_proposal), notice: payload[:notice] }
      format.json { render json: payload }
    end
  rescue ActiveRecord::RecordInvalid => error
    respond_to do |format|
      format.html { redirect_to goods_receive_quotation_proposal_path(@quotation_proposal), alert: error.message }
      format.json { render json: { error: error.message }, status: :unprocessable_entity }
    end
  end

  def new_invoice_request_assets
    redirect_to assets_path(invoice_request_id: params[:invoice_request_id], anchor: "asset-workspace")
  end

  def review_invoice_request
    @invoice_request = QuotationProposalVendorInvoiceRequest
      .includes(:maker_reviewed_by, quotation_proposal_vendor: :vendor_registration)
      .find_by(
        id: params[:invoice_request_id],
        quotation_proposal_vendor_id: @quotation_proposal.quotation_proposal_vendors.select(:id)
      )

    if @invoice_request.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Invoice request was not found."
      return
    end

    unless current_user == @quotation_proposal.user
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only maker can accept or return the vendor invoice."
      return
    end

    unless @invoice_request.uploaded?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only uploaded invoices can be reviewed."
      return
    end

    review_action = params[:invoice_review_action].to_s
    review_remark = params[:maker_review_remark].to_s.strip
    review_time = Time.current

    case review_action
    when "accept"
      @invoice_request.update!(
        status: "accepted",
        maker_review_remark: review_remark.presence,
        maker_reviewed_at: review_time,
        maker_reviewed_by: current_employee_master,
        accepted_at: review_time,
        returned_at: nil
      )

      @invoice_request.quotation_proposal_vendor.add_purchase_order_activity!(
        action_type: "goods_receive_invoice_accepted",
        actor_name: actor_display_name,
        actor_role: "Maker",
        employee_master: current_employee_master,
        user: current_user,
        note: review_remark.presence || "Vendor invoice accepted by maker.",
        occurred_at: review_time
      )

      NotificationDispatcher.notify_goods_receive_invoice_accepted(@quotation_proposal, @invoice_request.quotation_proposal_vendor, @invoice_request)
      redirect_to quotation_proposal_path(@quotation_proposal), notice: "Vendor invoice accepted successfully."
    when "return"
      if review_remark.blank?
        redirect_to quotation_proposal_path(@quotation_proposal), alert: "Return remark is required before sending invoice back to vendor."
        return
      end

      @invoice_request.update!(
        status: "returned",
        maker_review_remark: review_remark,
        maker_reviewed_at: review_time,
        maker_reviewed_by: current_employee_master,
        returned_at: review_time,
        accepted_at: nil,
        assets_created_at: nil
      )

      @invoice_request.quotation_proposal_vendor.add_purchase_order_activity!(
        action_type: "goods_receive_invoice_returned",
        actor_name: actor_display_name,
        actor_role: "Maker",
        employee_master: current_employee_master,
        user: current_user,
        note: review_remark,
        occurred_at: review_time
      )

      dispatch = @invoice_request.quotation_proposal_vendor.dispatch_record!
      sms_sent = QuotationVendorSmsGateway.send_goods_receive_invoice_return_link(dispatch, @invoice_request)
      NotificationDispatcher.notify_goods_receive_invoice_returned(@quotation_proposal, @invoice_request.quotation_proposal_vendor, @invoice_request)

      redirect_to quotation_proposal_path(@quotation_proposal), notice: "Vendor invoice returned successfully.#{sms_sent ? " Re-upload link has been sent to vendor." : " #{sms_delivery_failure_alert("SMS could not be delivered to vendor.")}"}"
    else
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Please choose a valid invoice review action."
    end
  end

  def assign_payment_references
    invoice_request_ids = Array(params[:invoice_request_ids]).reject(&:blank?).map(&:to_i)
    pdo_no = params[:pdo_no].to_s.strip
    rfp_no = params[:rfp_no].to_s.strip
    rfp_created_on = parse_finance_date(params[:rfp_created_on])

    if invoice_request_ids.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Please select at least one accepted invoice request."
      return
    end

    if pdo_no.blank? || rfp_no.blank? || rfp_created_on.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "PDO No, RFP No, and RFP Create Date are required."
      return
    end

    selected_requests = QuotationProposalVendorInvoiceRequest
      .includes(quotation_proposal_vendor: :vendor_registration)
      .where(id: invoice_request_ids, quotation_proposal_vendor_id: @quotation_proposal.quotation_proposal_vendors.select(:id))

    eligible_requests = selected_requests.select { |request| request.accepted? && !request.payment_reference_assigned? }

    if eligible_requests.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "No eligible accepted invoice request was selected for finance processing."
      return
    end

    marked_at = Time.current
    actor_employee = approval_actor_for(@quotation_proposal)

    QuotationProposalVendorInvoiceRequest.transaction do
      eligible_requests.each do |request|
        request.update!(
          pdo_no: pdo_no,
          rfp_no: rfp_no,
          rfp_created_on: rfp_created_on,
          payment_reference_marked_at: marked_at,
          payment_reference_marked_by: actor_employee
        )

        request.quotation_proposal_vendor.add_purchase_order_activity!(
          action_type: "invoice_sent_to_finance",
          actor_name: actor_display_name,
          actor_role: actor_role_label,
          note: "Invoice request #{request.id} marked for finance processing. PDO No: #{pdo_no}, RFP No: #{rfp_no}, RFP Create Date: #{rfp_created_on.strftime("%d-%m-%Y")}.",
          employee_master: actor_employee,
          user: current_user,
          occurred_at: marked_at
        )
      end
    end

    redirect_to quotation_proposal_path(@quotation_proposal), notice: "#{eligible_requests.size} invoice request(s) moved to finance queue successfully."
  end

  def update_payment_advice
    invoice_request_ids = Array(params[:invoice_request_ids]).reject(&:blank?).map(&:to_i).uniq

    if invoice_request_ids.blank?
      redirect_to payment_advice_quotation_proposals_path, alert: "Please select at least one finance-queued invoice request."
      return
    end

    unless finance_transaction_columns_available?
      redirect_to payment_advice_quotation_proposals_path, alert: "Finance transaction fields are not available yet. Please run db:migrate first."
      return
    end

    transaction_type = params[:transaction_type].to_s.strip
    transaction_no = params[:transaction_no].to_s.strip
    transaction_date = parse_finance_date(params[:transaction_date])

    if transaction_type.blank? || transaction_no.blank? || transaction_date.blank?
      redirect_to payment_advice_quotation_proposals_path, alert: "Transaction type, transaction number, and transaction date are required."
      return
    end

    unless QuotationProposalVendorInvoiceRequest::TRANSACTION_TYPES.include?(transaction_type)
      redirect_to payment_advice_quotation_proposals_path, alert: "Please choose a valid transaction type."
      return
    end

    selected_requests = QuotationProposalVendorInvoiceRequest
      .includes(quotation_proposal_vendor: [:vendor_registration, :quotation_proposal])
      .where(id: invoice_request_ids)

    eligible_requests = selected_requests.select(&:payment_advice_pending?)

    if eligible_requests.blank?
      redirect_to payment_advice_quotation_proposals_path, alert: "No eligible finance-queued invoice request was selected."
      return
    end

    advice_time = Time.current
    actor_employee = current_employee_master

    QuotationProposalVendorInvoiceRequest.transaction do
      eligible_requests.each do |invoice_request|
        invoice_request.update!(
          transaction_type: transaction_type,
          transaction_no: transaction_no,
          transaction_date: transaction_date,
          payment_advice_sent_at: advice_time,
          payment_advice_updated_by: actor_employee
        )

        proposal_vendor = invoice_request.quotation_proposal_vendor
        quotation_proposal = proposal_vendor.quotation_proposal

        proposal_vendor.add_purchase_order_activity!(
          action_type: "payment_advice_sent",
          actor_name: actor_display_name,
          actor_role: "Finance",
          note: "Finance payment details recorded for invoice request #{invoice_request.id}. Transaction Type: #{transaction_type}, Transaction No: #{transaction_no}, Transaction Date: #{transaction_date.strftime("%d-%m-%Y")}.",
          employee_master: actor_employee,
          user: current_user,
          occurred_at: advice_time
        )

        NotificationDispatcher.notify_invoice_payment_advice_sent(quotation_proposal, proposal_vendor, invoice_request, actor_name: actor_display_name)
      end
    end

    skipped_count = invoice_request_ids.size - eligible_requests.size
    notice = "#{eligible_requests.size} invoice request(s) updated successfully. Vendor notification API is pending integration."
    notice = "#{notice} #{skipped_count} selected record(s) were skipped because they were no longer pending." if skipped_count.positive?

    redirect_to payment_advice_quotation_proposals_path, notice: notice
  end

  def create_invoice_request_assets
    Asset.ensure_structured_code_columns_loaded!
    load_invoice_request_asset_context!
    return if performed?

    @asset_products = Product.includes(:product_varieties).order(:name)
    @asset_rows = asset_row_params
    created_assets = []

    if @asset_rows.blank?
      redirect_to assets_path(invoice_request_id: @invoice_request.id, anchor: "asset-workspace"), alert: "No asset rows were submitted."
      return
    end

    Asset.transaction do
      @asset_rows.each do |row|
        product_id = row[:product_id].presence
        stakeholder_category_id = row[:stakeholder_category_id].presence
        primary_office_category_id = row[:primary_office_category_id].presence
        secondary_office_category_id = row[:secondary_office_category_id].presence
        asset_code_date = row[:asset_code_date].presence

        if product_id.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Please select a product for every asset row."
        end

        if stakeholder_category_id.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Please select a stakeholder for every asset row."
        end

        if primary_office_category_id.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Please select the first location for every asset row."
        end

        if secondary_office_category_id.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Please select the second location for every asset row."
        end

        if asset_code_date.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Please add the asset code date for every asset row."
        end

        vendor_item = @invoice_request.quotation_proposal_vendor.vendor_items.find(row[:vendor_item_id])
        snapshot_item = @invoice_request.snapshot_items.find { |item| item[:vendor_item_id].to_i == vendor_item.id }

        unless invoice_item_fixed_asset?(snapshot_item, vendor_item)
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Asset can be created only when Fixed Asset Type is Yes."
        end

        product = Product.find(product_id)
        unique_product_code = row[:unique_product_code].to_s.strip.presence || product.product_code.to_s.strip.presence

        if unique_product_code.blank?
          raise ActiveRecord::RecordInvalid.new(Asset.new), "Product code is required for every asset row. Please add it in Product Entry or update the item no."
        end

        stakeholder = StakeholderCategory.find(stakeholder_category_id)
        primary_office = OfficeCategory.find(primary_office_category_id)
        secondary_office = secondary_office_category_id.present? ? OfficeCategory.find(secondary_office_category_id) : nil

        created_assets << Asset.create!(
          name: row[:asset_name].presence || vendor_item.item_name,
          product: product,
          unique_product_code: unique_product_code,
          stakeholder_category: stakeholder,
          primary_office_category: primary_office,
          secondary_office_category: secondary_office,
          asset_code_date: asset_code_date,
          quotation_proposal_vendor_invoice_request: @invoice_request,
          quotation_proposal_vendor_item: vendor_item
        )
      end

      @invoice_request.update!(assets_created_at: Time.current)
    end

    @invoice_request.quotation_proposal_vendor.add_purchase_order_activity!(
      action_type: "assets_created",
      actor_name: actor_display_name,
      actor_role: actor_role_label,
      note: "Assets created for invoice request #{@invoice_request.id} on #{@invoice_request.assets_created_at&.strftime("%d-%m-%Y %H:%M") || Time.current.strftime("%d-%m-%Y %H:%M")}.",
      employee_master: approval_actor_for(@quotation_proposal),
      user: current_user,
      occurred_at: @invoice_request.assets_created_at || Time.current
    )

    redirect_to asset_insurances_path(asset_ids: created_assets.map(&:id).join(",")),
                notice: "Assets have been created successfully. Please update insurance details below."
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => error
    redirect_to assets_path(invoice_request_id: @invoice_request.id, anchor: "asset-workspace"), alert: error.message
  end

  def score_vendor
    actor_employee = approval_actor_for(@quotation_proposal)
    unless actor_employee.present?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee member login required to save vendor score."
      return
    end

    if @quotation_proposal.criteria_based_scoring?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Please use the committee comparison matrix to save criteria-based marks."
      return
    end

    proposal_vendor = @quotation_proposal.quotation_proposal_vendors.find(params[:proposal_vendor_id])
    unless proposal_vendor.response_submitted?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee score can be added only after the vendor submits a response."
      return
    end

    score_record = proposal_vendor.committee_member_scores.find_or_initialize_by(employee_master: actor_employee)
    raw_score = params[:committee_score]
    score_record.update!(
      score: raw_score.present? ? raw_score.to_i : nil,
      remark: params[:committee_remark].to_s.strip.presence
    )
    @quotation_proposal.sync_vendor_rankings_and_selection!
    redirect_to quotation_proposal_path(@quotation_proposal), notice: "Your committee score has been updated."
  end

  def score_vendors
    actor_employee = approval_actor_for(@quotation_proposal)
    unless actor_employee.present?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Committee member login required to save vendor scores."
      return
    end

    if @quotation_proposal.criteria_based_scoring?
      updated = sync_committee_criteria_scores(actor_employee)
      @quotation_proposal.sync_vendor_rankings_and_selection!
      redirect_to quotation_proposal_path(@quotation_proposal), notice: updated.positive? ? "Your committee criteria marks have been updated." : "Your committee criteria marks have been saved."
      return
    end

    scores_param = params[:committee_scores]
    remarks = raw_committee_remarks
    scores = if scores_param.is_a?(ActionController::Parameters)
      scores_param.permit!.to_h
    elsif scores_param.respond_to?(:to_h)
      scores_param.to_h
    else
      {}
    end
    updated = 0

    @quotation_proposal.quotation_proposal_vendors.find_each do |proposal_vendor|
      next unless proposal_vendor.response_submitted?
      next unless scores.key?(proposal_vendor.id.to_s)

      raw_score = scores[proposal_vendor.id.to_s]
      score_record = proposal_vendor.committee_member_scores.find_or_initialize_by(employee_master: actor_employee)
      score_record.update!(
        score: raw_score.present? ? raw_score.to_i : nil,
        remark: remarks[proposal_vendor.id.to_s].to_s.strip.presence
      )
      updated += 1
    end

    @quotation_proposal.sync_vendor_rankings_and_selection!
    redirect_to quotation_proposal_path(@quotation_proposal), notice: updated.positive? ? "Your committee comparison scores have been updated." : "No committee score changes were submitted."
  end

  def select_vendor
    proposal_vendor = @quotation_proposal.quotation_proposal_vendors.find(params[:proposal_vendor_id])
    unless proposal_vendor.response_submitted?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only responded vendors can be selected."
      return
    end
    unless @quotation_proposal.vendor_matches_stakeholder?(proposal_vendor.vendor_registration)
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "This vendor does not belong to the same stakeholder as the quotation theme."
      return
    end

    @quotation_proposal.quotation_proposal_vendors.update_all(selected: false)
    proposal_vendor.update_column(:selected, true)
    @quotation_proposal.sync_selected_vendor_registration!(proposal_vendor.vendor_registration)
    @quotation_proposal.refresh_response_status!
    redirect_to quotation_proposal_path(@quotation_proposal), notice: "The vendor has been selected successfully."
  end

  private

  def set_quotation_proposal
    @quotation_proposal = QuotationProposal.includes(theme: :stakeholder_category, criteria_selections: :vendor_selection_criterion).find(params[:id])
  end

  def handle_quotation_not_found
    redirect_to quotation_proposals_path, alert: "The requested quotation proposal could not be found."
  end
  def selected_vendor_response_for(quotation_proposal)
    quotation_proposal.quotation_proposal_vendors
      .includes(vendor_items: :quotation_proposal_item)
      .find_by(vendor_registration_id: quotation_proposal.selected_vendor_registration_id)
  end

  def build_reused_purchase_order!(source_quotation, raw_quantities)
    source_vendor = selected_vendor_response_for(source_quotation)
    raise ArgumentError, "The selected vendor quotation could not be found." unless source_vendor

    source_items = source_quotation.quotation_proposal_items.order(:id).to_a
    created = nil
    created_items_by_source_id = {}

    QuotationProposal.transaction do
      created = QuotationProposal.new(
        theme: source_quotation.theme,
        # WRD: the same activity and order type (PO / Work Order / Agreement).
        activity_product: source_quotation.activity_product,
        order_document_type: source_quotation.order_document_type.presence || (source_quotation.agreement_mode? ? "agreement" : "purchase_order"),
        user: current_user,
        subject: "Purchase order created from reused quotation #{source_quotation.id}",
        proposal_end_date: Date.current + 7.days,
        remark: "Reused quotation ##{source_quotation.id}; only quantities were revised.",
        procurement_amount_bucket: source_quotation.procurement_amount_bucket,
        workflow_status: "vendor_selected",
        committee_approval_required: false,
        selected_vendor_registration: source_vendor.vendor_registration,
        reused_from_quotation_proposal: source_quotation,
        quotation_valid_until: source_quotation.quotation_valid_until
      )

      source_items.each do |source_item|
        quantity = raw_quantities.fetch(source_item.id.to_s, source_item.quantity).to_d
        raise ArgumentError, "Quantity for #{source_item.item_name} must be greater than zero." unless quantity.positive?
        created_items_by_source_id[source_item.id] = created.quotation_proposal_items.build(
          item_name: source_item.item_name,
          unit_id: source_item.unit_id,
          quantity: quantity,
          max_rate: source_item.max_rate,
          remark: source_item.remark
        )
      end

      created.quotation_proposal_vendors.build(
        vendor_registration: source_vendor.vendor_registration,
        response_status: "responded",
        selected: true,
        rank_position: 1,
        vendor_reference_no: source_vendor.vendor_reference_no,
        vendor_cover_note: source_vendor.vendor_cover_note,
        vendor_remark: source_vendor.vendor_remark
      )
      created.save!

      reused_vendor = created.quotation_proposal_vendors.first
      source_vendor.vendor_items.includes(:quotation_proposal_item).each do |source_item|
        reused_vendor.vendor_items.create!(
          quotation_proposal_item: created_items_by_source_id.fetch(source_item.quotation_proposal_item_id),
          quoted_rate: source_item.quoted_rate,
          gst_percentage: source_item.gst_percentage,
          remark: source_item.remark
        )
      end
      created.refresh_response_status!
    end

    created
  end


  def quotation_proposal_params
    permitted = params.require(:quotation_proposal).permit(
      :theme_id,
      :subject,
      :proposal_end_date,
      :remark,
      :procurement_amount_bucket,
      :thematic_head_id,
      :single_vendor_justification,
      :activity_product_id,
      :order_document_type,
      vendor_registration_ids: [],
      unregistered_vendors: [:id, :vendor_name, :firm_name, :mobile_no, :scan],
      vendor_selection_criterion_ids: [],
      quotation_proposal_items_attributes: [:id, :item_name, :unit_id, :quantity, :max_rate, :remark, :_destroy],
      committee_steps_attributes: [:id, :level, :employee_master_id, :remark, :status, :_destroy]
    )

    # Only touch the vendor list when the form sent it, so a partial update can
    # never silently remove every vendor.
    permitted[:vendor_registration_ids] = Array(permitted[:vendor_registration_ids]).reject(&:blank?) if permitted.key?(:vendor_registration_ids)
    permitted[:vendor_selection_criterion_ids] = Array(permitted[:vendor_selection_criterion_ids]).reject(&:blank?)
    if permitted.key?(:committee_steps_attributes)
      permitted[:committee_steps_attributes] = normalize_nested_collection(permitted[:committee_steps_attributes])
    end
    permitted
  end

  def normalize_nested_collection(attributes)
    case attributes
    when ActionController::Parameters
      attributes.to_h.values.map { |value| value.respond_to?(:to_h) ? value.to_h : value }
    when Hash
      attributes.values.map { |value| value.respond_to?(:to_h) ? value.to_h : value }
    else
      attributes
    end
  end

  def extract_nested_collection!(attributes, key)
    value = attributes.delete(key) || attributes.delete(key.to_sym)
    Array(value)
  end

  def raw_quotation_item_attributes
    raw_attributes = params.require(:quotation_proposal)[:quotation_proposal_items_attributes]
    return [] if raw_attributes.blank?

    case raw_attributes
    when ActionController::Parameters
      raw_attributes.to_unsafe_h.values
    when Hash
      raw_attributes.values
    else
      Array(raw_attributes)
    end
  end

  def build_quotation_items(quotation_proposal, item_attributes)
    Array(item_attributes).each do |attributes|
      item_params = normalize_item_attributes(attributes)
      next if ActiveModel::Type::Boolean.new.cast(item_params["_destroy"])
      next if skip_item_attributes?(item_params)

      quotation_proposal.quotation_proposal_items.build(item_params.except("id", "_destroy"))
    end
  end

  def sync_quotation_items(quotation_proposal, item_attributes)
    existing_items = quotation_proposal.quotation_proposal_items.index_by { |item| item.id.to_s }

    Array(item_attributes).each do |attributes|
      item_params = normalize_item_attributes(attributes)
      item_id = item_params["id"].to_s

      if ActiveModel::Type::Boolean.new.cast(item_params["_destroy"])
        remove_quotation_item!(quotation_proposal, existing_items[item_id]) if item_id.present?
        next
      end

      next if skip_item_attributes?(item_params)

      payload = item_params.slice("item_name", "unit_id", "quantity", "max_rate", "remark")

      if item_id.present? && existing_items[item_id]
        existing_items[item_id].update!(payload)
      else
        quotation_proposal.quotation_proposal_items.create!(payload)
      end
    end
  end

  # Each selected vendor gets an empty row per item, which blocks a plain delete
  # (foreign key). Those empty rows go with the item; once a vendor has quoted
  # or goods were received, the item is kept and the maker is told why.
  def remove_quotation_item!(quotation_proposal, item)
    return if item.blank?

    vendor_items = QuotationProposalVendorItem.where(quotation_proposal_item_id: item.id)
    vendor_data_present = vendor_items.where.not(quoted_rate: nil)
      .or(vendor_items.where(goods_received: true))
      .or(vendor_items.where("received_quantity > 0"))
      .exists?

    if vendor_data_present
      quotation_proposal.errors.add(:base, "\"#{item.item_name}\" cannot be removed because a vendor has already quoted for it or goods were received.")
      raise ActiveRecord::RecordInvalid, quotation_proposal
    end

    vendor_items.destroy_all
    item.destroy!
  end

  def normalize_item_attributes(attributes)
    case attributes
    when ActionController::Parameters
      attributes.to_h.stringify_keys
    when Hash
      attributes.stringify_keys
    else
      {}
    end
  end

  def skip_item_attributes?(item_params)
    return true if item_params.blank?

    item_params["item_name"].blank? &&
      item_params["unit_id"].blank? &&
      item_params["quantity"].blank? &&
      item_params["remark"].blank?
  end

  def quotation_scope
    QuotationProposal.includes(
      :theme,
      :user,
      :thematic_head,
      :quotation_proposal_items,
      :vendor_registrations,
      { committee_steps: :employee_master },
      { quotation_proposal_vendors: [:vendor_registration, :committee_member_scores, { vendor_items: { quotation_proposal_item: :unit } }] },
      approval_request: { approval_steps: :employee_master }
    )
  end

  def own_quotation_scope
    return quotation_scope if admin_user?

    quotation_scope.where(user_id: current_user.id)
  end

  def can_access_menu?(identifier)
    return true if admin_user?
    return finance_queue_access? if identifier == "payment_advice_queue"

    employee = current_employee_master
    return false unless employee
    return true if every_employee_menu?(identifier)

    return false if role_menu_permissions.empty?

    if identifier == "quotation_proposal_main"
      return true if role_menu_viewable?("quotation_proposal_form")
      return true if role_menu_viewable?("quotation_proposal_list")
      return true if finance_queue_access?
    end

    role_menu_viewable?(identifier)
  end

  def authorize_quotation_form_access!
    return if can_access_menu?("quotation_proposal_form") && quotation_proposal_maker?

    redirect_to root_path, alert: "You are not authorized to access Quotation Proposal form."
  end

  def authorize_quotation_list_access!
    return if can_access_menu?("quotation_proposal_list") || can_access_menu?("quotation_proposal_form")

    redirect_to root_path, alert: "You are not authorized to view Quotation Proposal list."
  end

  def authorize_payment_advice_access!
    return if finance_queue_access?

    redirect_to root_path, alert: "You are not authorized to view Payment Advice Queue."
  end

  def authorize_quotation_view_access!
    return if admin_user?
    return if @quotation_proposal.user_id == current_user.id
    return if quotation_reached_current_approver?(@quotation_proposal)
    return if @quotation_proposal.thematic_head_requested_at.present? && @quotation_proposal.thematic_head?(current_approval_employee_ids)

    redirect_to root_path, alert: "You are not authorized to view this Quotation Proposal."
  end

  # Committee members can open a proposal only once it has reached them
  # (their step is pending or already actioned), not while it is still a draft
  # or waiting on an earlier level.
  def quotation_reached_current_approver?(quotation_proposal)
    steps = quotation_proposal.approval_request&.approval_steps.presence || quotation_proposal.committee_steps
    # Once sent to the vendors the committee reviews the responses, even when
    # it did not approve the request first (Without Committee).
    sent = quotation_proposal.sent_to_vendors_at.present?
    steps.any? { |step| (sent || step.status.in?(ApprovalStep::REACHED_STATUSES)) && employee_matches_current_login?(step.employee_master) }
  end

  # The maker (or an admin) sends the quotation to the vendors; after a
  # Without Committee decision the Thematic Head may send it too.
  def authorize_vendor_dispatch!
    return if admin_user? || @quotation_proposal.user_id == current_user.id
    return if @quotation_proposal.vendor_dispatch_allowed_for_thematic_head?(current_approval_employee_ids)

    redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only the maker or the Thematic Head can send this quotation to the vendors."
  end

  # When a Thematic Head is chosen the head builds the committee, so committee
  # rows posted from the maker's form are ignored.
  def drop_committee_rows_for_thematic_head!(attrs, quotation_proposal)
    head_id = attrs.key?("thematic_head_id") ? attrs["thematic_head_id"] : quotation_proposal&.thematic_head_id
    return if head_id.blank?

    attrs.delete("committee_steps_attributes")
    attrs.delete(:committee_steps_attributes)
  end

  def authorize_thematic_head!
    return if @quotation_proposal.thematic_head?(current_approval_employee_ids)

    redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only the selected Thematic Head can make this decision."
  end

  def ensure_quotation_owner_access!
    return if admin_user? || @quotation_proposal.user_id == current_user.id

    redirect_to list_quotation_proposals_path, alert: "Only the creator can perform this action on the quotation proposal."
  end

  def ensure_agreement_view_access!
    return if admin_user? || @quotation_proposal.user_id == current_user.id

    return if agreement_approver_for_quotation?(@quotation_proposal.id)

    redirect_to list_quotation_proposals_path, alert: "Only the creator or the agreement approver can open this agreement."
  end

  # Stop dam / earthen dam: the agreement replaces the PO, except where a PO
  # was already sent before the agreement existed.
  def agreement_flow_for?(proposal_vendor)
    @quotation_proposal.agreement_mode? &&
      (!proposal_vendor.purchase_order_sent? || proposal_vendor.agreement_approval_request.present?)
  end

  def load_agreement_context!
    unless @quotation_proposal.agreement_mode?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "This quotation uses a purchase order, not an agreement."
      return false
    end

    load_purchase_order_context!
    !performed?
  end


  def ensure_quotation_change_allowed!
    return if admin_user? || !@quotation_proposal.approval_locked?

    redirect_to quotation_proposal_path(@quotation_proposal),
                alert: "Approved quotation proposals cannot be edited or deleted."
  end

  # Up to 50K the maker may add vendors without a registration (name, firm,
  # mobile). They become provisional vendor registrations and join the chosen
  # vendors. Returns an error message, or nil.
  def merge_unregistered_vendors!(attrs, quotation_proposal)
    rows = Array(attrs.delete("unregistered_vendors") || attrs.delete(:unregistered_vendors))
      .map { |row| row.to_h.stringify_keys }
      .reject { |row| row.values_at("vendor_name", "firm_name", "mobile_no").all?(&:blank?) }
    # Unregistered vendors already on the quotation come back only through
    # their rows: a removed row takes the vendor off the quotation.
    existing_unregistered_ids = quotation_proposal ? quotation_proposal.vendor_registrations.where(provisional: true).pluck(:id) : []
    return if rows.empty? && existing_unregistered_ids.empty?

    bucket = attrs["procurement_amount_bucket"].presence || quotation_proposal&.procurement_amount_bucket
    if rows.any? && !bucket.in?(QuotationProposal::REGISTRATION_OPTIONAL_BUCKETS)
      return "Unregistered vendors can only be added for quotations above 10K."
    end

    # Kept so a form shown again after an error still has the typed rows.
    @unregistered_vendor_rows = rows.map { |row| row.slice("id", "vendor_name", "firm_name", "mobile_no") }
    # Rows with an id edit an unregistered vendor already on this quotation.
    editable_ids = existing_unregistered_ids

    mobiles = []
    rows.each do |row|
      row_id = row["id"].presence&.to_i
      return "This unregistered vendor is no longer on the quotation. Reload the page and try again." if row_id && !editable_ids.include?(row_id)
      return "Enter the name of every unregistered vendor." if row["vendor_name"].to_s.strip.blank?
      mobile = row["mobile_no"].to_s.gsub(/\D/, "").last(10)
      return "Enter a valid 10-digit mobile number for #{row['vendor_name']}." unless mobile.match?(VendorRegistration::MOBILE_NO_FORMAT)
      return "Mobile #{mobile} is entered for more than one unregistered vendor. Each vendor needs its own mobile number." if mobiles.include?(mobile)
      mobiles << mobile

      registered = VendorRegistration.registered.with_mobile(mobile).order(:id).first
      if registered
        return "Duplicate vendor: mobile #{mobile} is already registered as #{registered.duplicate_label} " \
               "(#{registered.registration_status_label}). Select that vendor from the Vendor List instead of adding it again."
      end
      if row_id && (other = VendorRegistration.with_mobile(mobile).where.not(id: row_id).first)
        return "Duplicate vendor: mobile #{mobile} already belongs to #{other.duplicate_label}. Each vendor needs its own mobile number."
      end
    end

    theme = Theme.find_by(id: attrs["theme_id"].presence || quotation_proposal&.theme_id)
    ids = if attrs.key?("vendor_registration_ids")
      Array(attrs["vendor_registration_ids"]).reject(&:blank?).map(&:to_i)
    else
      quotation_proposal&.vendor_registration_ids || []
    end
    ids -= existing_unregistered_ids
    @unregistered_vendor_scans = {}
    @unregistered_vendor_ids = []
    @created_unregistered_vendor_ids = []
    rows.each do |row|
      vendor = if row["id"].present?
        VendorRegistration.find(row["id"]).tap do |existing|
          name = row["vendor_name"].to_s.squish
          existing.update_columns(vendor_name: name, firm_name: row["firm_name"].to_s.squish.presence || name,
                                  mobile_no: row["mobile_no"].to_s.gsub(/\D/, "").last(10), updated_at: Time.current)
        end
      else
        VendorRegistration.create_provisional!(vendor_name: row["vendor_name"], firm_name: row["firm_name"],
                                               mobile_no: row["mobile_no"], user: current_user, theme: theme)
      end
      ids << vendor.id
      @unregistered_vendor_ids << vendor.id
      @created_unregistered_vendor_ids << vendor.id if vendor.previously_new_record?
      @unregistered_vendor_scans[vendor.id] = row["scan"] if row["scan"].respond_to?(:original_filename)
    end
    attrs["vendor_registration_ids"] = ids.uniq
    nil
  rescue ArgumentError, ActiveRecord::RecordInvalid => error
    error.message
  end

  # A new quotation that failed to save: the typed unregistered rows are shown
  # again (they are not ticked in the Vendor List), and vendors created just
  # now for them are removed, so a second save does not leave extras behind.
  def undo_unregistered_vendors_for_new!(quotation_proposal)
    return if @unregistered_vendor_ids.blank?

    quotation_proposal.vendor_registration_ids = quotation_proposal.vendor_registrations.map(&:id) - @unregistered_vendor_ids
    VendorRegistration.where(id: @created_unregistered_vendor_ids, provisional: true).find_each do |vendor|
      vendor.destroy! unless QuotationProposalVendor.exists?(vendor_registration_id: vendor.id)
    end
  end

  # The quotation scans uploaded with unregistered vendors go to their
  # quotation documents (the same place as "Enter Physical Quote").
  def attach_unregistered_vendor_scans!(quotation_proposal)
    return if @unregistered_vendor_scans.blank?

    quotation_proposal.quotation_proposal_vendors.where(vendor_registration_id: @unregistered_vendor_scans.keys).each do |proposal_vendor|
      proposal_vendor.vendor_documents.attach(@unregistered_vendor_scans[proposal_vendor.vendor_registration_id])
    end
  end

  def load_form_collections
    stakeholder_id = quotation_form_stakeholder_id

    @themes = Theme.includes(:stakeholder_category)
    @themes = @themes.where(stakeholder_category_id: stakeholder_id) if stakeholder_id.present?
    @themes = @themes.order(:name)

    @units = Unit.order(:name)
    @products = Product.includes(:theme).order(:name)
    @product_varieties = ProductVariety.includes(product: :theme).order(:name)
    @vendors = VendorRegistration
      .includes(:themes, :approval_request)
      .left_joins(:themes)
      .joins(:approval_request)
      .where(approval_requests: { status: "approved" })
    # Any approved vendor can be picked for any quotation, whatever its
    # stakeholder or theme (vendors of the chosen theme are listed first).
    @vendors = @vendors.distinct
      .order(:vendor_name)
    # Unregistered (provisional) vendors already on this quotation are shown as
    # editable rows in the unregistered vendors box, not in the Vendor List.
    if @quotation_proposal&.persisted?
      @unregistered_vendor_rows ||= @quotation_proposal.vendor_registrations.where(provisional: true).order(:id).map do |vendor|
        { "id" => vendor.id, "vendor_name" => vendor.vendor_name, "firm_name" => vendor.firm_name_for_display, "mobile_no" => vendor.mobile_no }
      end
    end
    @vendor_selection_criteria = VendorSelectionCriterion
      .includes(:theme)
      .where(theme_id: @themes.select(:id))
      .joins(:theme)
      .order("themes.name ASC, vendor_selection_criteria.criteria ASC")
    maker_employee_ids = [
      @quotation_proposal&.user&.employee_master&.id,
      current_employee_master&.id
    ].compact.uniq
    @committee_members = EmployeeMaster.where.not(id: maker_employee_ids).order(:name)
    @committee_policy = QuotationProposal.committee_policy_directory
  end

  def persist_quotation_proposal_with_criteria(quotation_proposal, selected_criteria_ids)
    QuotationProposal.transaction do
      quotation_proposal.apply_configured_committee!
      quotation_proposal.save!
      quotation_proposal.sync_vendor_selection_criteria!(selected_criteria_ids)
    end
    true
  rescue ActiveRecord::RecordInvalid => error
    attach_record_errors(quotation_proposal, error.record)
    false
  end

  # A vendor taken off the quotation has an empty row per item, which blocks a
  # plain delete (foreign key); its rows go with it. A vendor that already
  # responded is kept and the maker is told why.
  def remove_deselected_vendors!(quotation_proposal, attrs)
    return unless attrs.key?("vendor_registration_ids") || attrs.key?(:vendor_registration_ids)

    keep_ids = Array(attrs["vendor_registration_ids"] || attrs[:vendor_registration_ids]).reject(&:blank?).map(&:to_i)
    removed = quotation_proposal.quotation_proposal_vendors.includes(:vendor_registration).where.not(vendor_registration_id: keep_ids).to_a
    return if removed.empty?

    responded = removed.select(&:response_submitted?)
    if responded.any?
      quotation_proposal.errors.add(:base, "#{responded.map { |row| row.vendor_registration.display_name }.to_sentence} already responded and cannot be removed.")
      raise ActiveRecord::RecordInvalid, quotation_proposal
    end

    removed.each(&:destroy!)
    quotation_proposal.quotation_proposal_vendors.reset
    quotation_proposal.vendor_registrations.reset
  end

  def update_quotation_proposal_with_criteria(quotation_proposal, attrs, item_attributes, selected_criteria_ids)
    QuotationProposal.transaction do
      remove_deselected_vendors!(quotation_proposal, attrs)
      quotation_proposal.assign_attributes(attrs)
      quotation_proposal.apply_configured_committee! unless quotation_proposal.approval_locked?
      quotation_proposal.save!
      quotation_proposal.approval_request&.destroy! if quotation_proposal.committee_not_required?
      sync_quotation_items(quotation_proposal, item_attributes)
      quotation_proposal.sync_vendor_selection_criteria!(selected_criteria_ids)
    end
    true
  rescue ActiveRecord::RecordInvalid => error
    attach_record_errors(quotation_proposal, error.record)
    false
  end

  def attach_record_errors(target_record, error_record)
    return if error_record.blank? || error_record == target_record

    message = error_record.errors.full_messages.to_sentence.presence
    target_record.errors.add(:base, message) if message.present?
  end

  def extract_vendor_selection_criterion_ids!(attributes)
    value = attributes.delete("vendor_selection_criterion_ids") || attributes.delete(:vendor_selection_criterion_ids)
    Array(value).reject(&:blank?).map(&:to_i).uniq
  end

  def raw_committee_criteria_scores
    criteria_scores = params[:committee_criteria_scores]

    case criteria_scores
    when ActionController::Parameters
      criteria_scores.to_unsafe_h
    when Hash
      criteria_scores
    else
      {}
    end
  end

  def raw_committee_remarks
    remarks = params[:committee_remarks]

    case remarks
    when ActionController::Parameters
      remarks.to_unsafe_h
    when Hash
      remarks
    else
      {}
    end
  end

  def sync_committee_criteria_scores(actor_employee)
    available_selection_ids = @quotation_proposal.criteria_selections.pluck(:id)
    submitted_scores = raw_committee_criteria_scores
    submitted_remarks = raw_committee_remarks
    updated = 0

    @quotation_proposal.quotation_proposal_vendors.find_each do |proposal_vendor|
      next unless proposal_vendor.response_submitted?

      score_payload = submitted_scores[proposal_vendor.id.to_s]
      updated += proposal_vendor.sync_committee_criteria_scores!(
        employee: actor_employee,
        available_selection_ids: available_selection_ids,
        score_by_selection_id: score_payload
      )

      score_record = proposal_vendor.committee_member_scores.find_or_initialize_by(employee_master: actor_employee)
      remark_value = submitted_remarks[proposal_vendor.id.to_s].to_s.strip.presence
      if score_record.remark != remark_value
        score_record.remark = remark_value
        score_record.save! if score_record.new_record? || score_record.changed?
        updated += 1
      end
    end

    updated
  end

  def quotation_form_stakeholder_id
    return @quotation_proposal.theme&.stakeholder_category_id if @quotation_proposal&.theme&.stakeholder_category_id.present?

    if @quotation_proposal&.theme_id.present?
      theme_stakeholder_id = Theme.where(id: @quotation_proposal.theme_id).pick(:stakeholder_category_id)
      return theme_stakeholder_id if theme_stakeholder_id.present?
    end

    return current_employee_master.stakeholder_category_id if current_employee_master&.stakeholder_category_id.present?

    current_user&.vendor_registrations&.where.not(stakeholder_category_id: nil)&.order(:id)&.pick(:stakeholder_category_id)
  end

  def load_purchase_order_context!
    @selected_proposal_vendor = @quotation_proposal.quotation_proposal_vendors
      .includes(
        :vendor_registration,
        :purchase_order_authorized_by,
        :purchase_order_reply_updated_by,
        purchase_order_activities: :employee_master,
        vendor_items: { quotation_proposal_item: :unit },
        invoice_requests: [:assets, { vendor_invoices_attachments: :blob }]
      )
      .find_by(vendor_registration_id: @quotation_proposal.selected_vendor_registration_id)

    if @selected_proposal_vendor.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Selected vendor response was not found for purchase order."
      return
    end

    # Up to 50K the selected vendor may not be registered yet: the purchase
    # order (or agreement) waits until its registration is approved.
    if @quotation_proposal.selected_vendor_registration_pending?
      redirect_to quotation_proposal_path(@quotation_proposal),
                  alert: "#{@selected_proposal_vendor.vendor_registration.display_name} must complete the vendor registration (approved by Finance) before the purchase order. Use Send Registration Link."
      return
    end

    vendor_remark_lines = @selected_proposal_vendor.vendor_remark.to_s.lines.map(&:strip).reject(&:blank?)
    @po_payment_terms = vendor_remark_lines.find { |line| line.downcase.start_with?("payment terms and condition:") }&.split(":", 2)&.last.to_s.strip
    @po_completion_terms = vendor_remark_lines.find { |line| line.downcase.start_with?("date of completion:") }&.split(":", 2)&.last.to_s.strip
    @po_warranty_terms = vendor_remark_lines.find { |line| line.downcase.start_with?("warranty period:") }&.split(":", 2)&.last.to_s.strip
    @po_earnest_money_terms = vendor_remark_lines.find { |line| line.downcase.start_with?("ernest money deposit:") || line.downcase.start_with?("earnest money deposit:") }&.split(":", 2)&.last.to_s.strip
    current_year = Date.current.year
    next_year_short = (current_year + 1).to_s.last(2)
    @purchase_order_year_label = "#{current_year}-#{next_year_short}"
    stakeholder_code = @quotation_proposal.theme&.stakeholder_category&.name.to_s.strip.presence || "ASA"
    @purchase_order_number = "#{stakeholder_code}/#{@quotation_proposal.order_document_short}/#{@quotation_proposal.id}/#{@purchase_order_year_label}"
    @authorized_by_options = EmployeeMaster.order(:name)
    @purchase_order_authorized_by_locked = @selected_proposal_vendor.purchase_order_sent_at.present? && @selected_proposal_vendor.purchase_order_authorized_by.present?
    @authorized_by =
      if @purchase_order_authorized_by_locked
        @selected_proposal_vendor.purchase_order_authorized_by
      else
        @authorized_by_options.find_by(id: params[:authorized_by_id]) || @selected_proposal_vendor.purchase_order_authorized_by || current_employee_master
      end
    @purchase_order_due_date = params[:purchase_order_due_date].presence || @selected_proposal_vendor.purchase_order_due_date
  end

  def load_goods_receive_context!
    @goods_receive_vendor = @quotation_proposal.quotation_proposal_vendors
      .includes(:vendor_registration, vendor_items: { quotation_proposal_item: :unit }, invoice_requests: [:assets, { vendor_invoices_attachments: :blob }])
      .find_by(vendor_registration_id: @quotation_proposal.selected_vendor_registration_id)

    if @goods_receive_vendor.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Selected vendor was not found for goods receive."
      return
    end

    unless @goods_receive_vendor.purchase_order_status == "accepted"
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Goods receive can be updated only after the #{@quotation_proposal.order_document_label.downcase} is accepted."
      return
    end
  end

  def load_invoice_request_asset_context!
    @invoice_request = QuotationProposalVendorInvoiceRequest
      .includes(
        :assets,
        quotation_proposal_vendor: [
          :vendor_registration,
          { vendor_items: { quotation_proposal_item: :unit } }
        ]
      )
      .find_by(id: params[:invoice_request_id], quotation_proposal_vendor_id: @quotation_proposal.quotation_proposal_vendors.select(:id))

    if @invoice_request.blank?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Invoice request was not found."
      return
    end

    unless @invoice_request.accepted?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Assets can be created only after maker accepts the uploaded invoice."
      return
    end

    if @invoice_request.assets_created?
      redirect_to quotation_proposal_path(@quotation_proposal), alert: "Assets have already been created for this invoice request."
    end
  end

  def parse_purchase_order_due_date
    raw_value = params[:purchase_order_due_date].presence
    return @selected_proposal_vendor.purchase_order_due_date if raw_value.blank?

    Date.parse(raw_value)
  rescue ArgumentError
    nil
  end

  def actor_display_name
    current_employee_master&.name.presence || current_user&.email.to_s
  end

  def actor_role_label
    return "Maker" if current_user == @quotation_proposal.user
    return "Committee" if @quotation_proposal.committee_user?(current_user)

    "System"
  end

  def parse_boolean_param(value)
    normalized_value = value.to_s.strip.downcase
    return true if normalized_value.in?(%w[yes true 1])
    return false if normalized_value.in?(%w[no false 0])

    nil
  end

  def build_received_batch_item(vendor_item, receive_now_quantity, fixed_asset_value)
    {
      vendor_item_id: vendor_item.id,
      quotation_proposal_item_id: vendor_item.quotation_proposal_item_id,
      item_name: vendor_item.item_name,
      unit_name: vendor_item.unit&.name,
      ordered_quantity: vendor_item.quantity.to_s,
      received_quantity: receive_now_quantity.to_s,
      cumulative_received_quantity: (vendor_item.received_quantity.to_d + receive_now_quantity).to_s,
      fixed_asset: fixed_asset_value
    }
  end

  def goods_receive_invoice_note_for(received_batch_items)
    summary = received_batch_items.map do |item|
      "#{item[:item_name]} #{item[:received_quantity]} #{item[:unit_name]}".strip
    end.join(", ")
    "Goods received and invoice requested for: #{summary}"
  end

  def parse_finance_date(raw_value)
    return if raw_value.blank?

    Date.parse(raw_value.to_s)
  rescue ArgumentError
    nil
  end

  def finance_transaction_columns_available?
    required_columns = %w[transaction_type transaction_no transaction_date]
    required_columns.all? { |column_name| QuotationProposalVendorInvoiceRequest.column_names.include?(column_name) }
  end

  def build_invoice_request_asset_rows(invoice_request)
    rows = []
    suggested_stakeholder_id =
      invoice_request.quotation_proposal_vendor.quotation_proposal.theme&.stakeholder_category_id ||
      invoice_request.quotation_proposal_vendor.vendor_registration&.stakeholder_category_id

    invoice_request.snapshot_items.each do |item|
      vendor_item = invoice_request.quotation_proposal_vendor.vendor_items.find { |record| record.id == item[:vendor_item_id].to_i }
      next unless invoice_item_fixed_asset?(item, vendor_item)

      suggested_product = Product.find_by(name: item[:item_name])
      target_quantity = item[:cumulative_received_quantity].presence || item[:received_quantity]
      existing_assets_count = vendor_item.assets.count
      quantity_count = [target_quantity.to_d.to_i - existing_assets_count, 0].max

      quantity_count.times do |index|
        rows << {
          vendor_item_id: vendor_item.id,
          asset_name: item[:item_name],
          suggested_product_id: suggested_product&.id,
          stakeholder_category_id: suggested_stakeholder_id,
          primary_office_category_id: nil,
          secondary_office_category_id: nil,
          asset_code_date: nil,
          unit_name: item[:unit_name],
          row_label: "#{item[:item_name]} ##{existing_assets_count + index + 1}",
          unique_product_code: suggested_product&.product_code
        }
      end
    end

    rows
  end

  def invoice_item_fixed_asset?(item, vendor_item)
    return false unless vendor_item
    return vendor_item.fixed_asset == true unless item&.key?(:fixed_asset)

    ActiveModel::Type::Boolean.new.cast(item[:fixed_asset]) == true
  end

  def asset_row_params
    params.fetch(:asset_rows, {}).permit!.to_h.values.map do |row|
      row.to_h.symbolize_keys
    end
  end

  # Only the 1st member is chosen by the maker; members 2 and 3 are applied
  # from the procurement policy when the proposal is saved.
  def build_committee_steps(quotation_proposal)
    return if quotation_proposal.committee_steps.reject(&:marked_for_destruction?).any? { |step| step.level.to_i == 1 }

    quotation_proposal.committee_steps.build(level: 1, status: "waiting")
  end

  def sync_quotation_approval_requests!
    # Approved/rejected requests are final; each later event refreshes its own
    # record, so only open workflows are re-synced when a list is opened.
    ApprovalRequest.sync_scope!(
      ApprovalRequest.includes(:approval_channel, :approvable, :approval_steps)
        .where(form_name: ["Quotation Proposal", "Quotation Request"]).active_workflow
    )
  end

  def start_quotation_approval_request!(quotation_proposal)
    unless quotation_proposal.committee_approval_required?
      quotation_proposal.send_to_vendors!
      return true
    end

    return false if quotation_proposal.approval_request.present?

    approval_request = quotation_proposal.bootstrap_approval_request_from_committee!
    return false unless approval_request

    NotificationDispatcher.notify_pending_approval_steps(approval_request)
    true
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound
    false
  end

  def authorize_committee_comparison_access!
    # Only a request with no committee at all lets the maker pick the vendor.
    no_committee = @quotation_proposal.committee_not_required? && !@quotation_proposal.committee_reviews_responses?
    return if no_committee && (admin_user? || @quotation_proposal.user_id == current_user.id)

    return if committee_scoring_allowed_for?(@quotation_proposal)

    redirect_to quotation_proposal_path(@quotation_proposal), alert: "Only committee members can score vendors and select the final vendor."
  end

  def committee_scoring_allowed_for?(quotation_proposal)
    return false if quotation_proposal.blank?

    step_scope = if quotation_proposal.approval_request.present?
      quotation_proposal.approval_request.approval_steps.includes(:employee_master)
    else
      quotation_proposal.committee_steps.includes(:employee_master)
    end

    step_scope.any? { |step| employee_matches_current_login?(step.employee_master) }
  end

  def sms_delivery_failure_alert(default_message)
    sms_error = QuotationVendorSmsGateway.last_error_message
    [default_message, sms_error].compact.join(" ")
  end

end
