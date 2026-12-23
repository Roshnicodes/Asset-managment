class ApplicationController < ActionController::Base
  include ApprovalRequestsHelper
  helper QrCodesHelper
  helper QuotationVendorQrsHelper
  before_action :set_no_store_headers
  before_action :authenticate_user!, unless: :devise_controller?
  before_action :authorize_rbac_menu_access!, unless: :devise_controller?
  before_action :configure_permitted_parameters, if: :devise_controller?
  allow_browser versions: :modern

  RBAC_MENU_BY_CONTROLLER = {
    "allocations" => "allocation",
    "approval_channels" => "approval_channels",
    "asset_insurances" => "assets",
    "assets" => "assets",
    "blocks" => "lg_block",
    "districts" => "lg_district",
    "document_masters" => "documents",
    "employee_masters" => "employee_master",
    "fcos" => "office_category_name",
    "firms" => "firms",
    "menu_permissions" => "rbac_master",
    "office_categories" => "office_category_name",
    "office_category_masters" => "office_category_master",
    "banks" => "payment_advice_studio",
    "payment_advices" => "payment_advice_studio",
    "pmus" => "office_category_name",
    "product_varieties" => "product_varieties",
    "products" => "products",
    "quotation_proposals" => {
      "show" => "quotation_proposal_main",
      "approve_committee" => "quotation_proposal_main",
      "return_committee" => "quotation_proposal_main",
      "score_vendor" => "quotation_proposal_main",
      "score_vendors" => "quotation_proposal_main",
      "select_vendor" => "quotation_proposal_main",
      "list" => "quotation_proposal_list",
      "payment_advice" => "payment_advice_queue",
      "update_payment_advice" => "payment_advice_queue",
      "default" => "quotation_proposal_form"
    },
    "registration_types" => "registration_types",
    "service_types" => "service_types",
    "stakeholder_categories" => "stakeholder_categories",
    "states" => "lg_state",
    "themes" => "vendor_themes",
    "tos" => "office_category_name",
    "units" => "units",
    "vendor_bank_masters" => "banks",
    "vendor_registration_invitations" => {
      "show" => "vendor_registration_main",
      "resend" => "vendor_registration",
      "default" => "vendor_registration"
    },
    "vendor_registrations" => {
      "show" => "vendor_registration_main",
      "print" => "vendor_registration_main",
      "list" => "vendor_registration_list",
      "default" => "vendor_registration"
    },
    "vendor_selection_criteria" => "vendor_selection_criteria"
  }.freeze

  RBAC_ADMIN_ONLY_ACTIONS = %w[
    destroy destroy_selected edit import reset_login_password sync_logins update update_all
  ].freeze

  # Makers revise their own quotation requests and vendor registrations (for
  # example after a committee return). These controllers check ownership and
  # the approval lock themselves, so edit/update is not admin-only there.
  OWNER_EDITABLE_CONTROLLERS = %w[quotation_proposals vendor_registrations].freeze

  # Every employee can be a maker (quotation approval follows the theme's
  # channel), so these menus are open to every employee without RBAC rows.
  # Edit and delete stay admin-only (RBAC_ADMIN_ONLY_ACTIONS).
  EVERY_EMPLOYEE_MENUS = %w[
    lg_main lg_state lg_district lg_block
    vendor_selection_criteria products product_varieties
    vendor_registration vendor_registration_list
    quotation_proposal_form quotation_proposal_list
    banks assets
  ].freeze
  # Sidebar groups of those menus. Their record pages (show) are not opened
  # to everyone: an employee opens their own records (own_record_view_request?).
  EVERY_EMPLOYEE_MENU_GROUPS = %w[vendor_registration_main quotation_proposal_main].freeze

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  helper_method :current_employee_master
  helper_method :unread_notifications_count
  helper_method :admin_user?
  helper_method :current_login_email
  helper_method :current_approval_employee_ids
  helper_method :approval_actor_for
  helper_method :employee_matches_current_login?
  helper_method :finance_queue_access?
  helper_method :payment_advice_studio_access?
  helper_method :senior_manager_finance?
  helper_method :can_manage_rbac_menu_records?
  helper_method :vendor_registration_maker?
  helper_method :quotation_proposal_maker?
  helper_method :role_menu_permissions
  helper_method :role_menu_any_viewable?
  helper_method :role_menu_viewable?
  helper_method :every_employee_menu?

  def current_employee_master
    return @current_employee_master if defined?(@current_employee_master)

    lookup_email = current_user&.email.to_s.strip.downcase
    @current_employee_master =
      if lookup_email.present?
        current_user&.employee_master || EmployeeMaster.find_by("LOWER(TRIM(email_id)) = ?", lookup_email)
      end
  end

  def unread_notifications_count
    return 0 unless current_user

    @unread_notifications_count ||= current_user.notifications.where(status: "unread").count
  end

  # Menu permission rows of the logged-in employee's role, loaded once per
  # request (the sidebar checks many menus on every page).
  def role_menu_permissions
    return @role_menu_permissions if defined?(@role_menu_permissions)

    employee = current_employee_master
    @role_menu_permissions =
      if employee
        MenuPermission.where(stakeholder_category_id: employee.stakeholder_category_id, designation: employee.designation)
                      .order(:id).pluck(:menu_identifier, :can_view)
      else
        []
      end
  end

  def every_employee_menu?(identifier)
    current_employee_master.present? && EVERY_EMPLOYEE_MENUS.include?(identifier)
  end

  # true when any of the given menus is viewable for the role.
  def role_menu_any_viewable?(identifiers)
    identifiers = Array(identifiers)
    role_menu_permissions.any? { |menu_identifier, can_view| can_view && identifiers.include?(menu_identifier) }
  end

  # The role's permission row for one menu (first row, like find_by).
  def role_menu_viewable?(identifier)
    role_menu_permissions.find { |menu_identifier, _| menu_identifier == identifier }&.last == true
  end

  def current_login_email
    current_user&.email.to_s.strip.downcase
  end

  def admin_user?
    return false unless current_user

    current_user.admin? || current_employee_master&.user_type.to_s.strip.casecmp("Admin").zero?
  end

  def current_approval_employee_ids
    return @current_approval_employee_ids if defined?(@current_approval_employee_ids)

    ids = []
    ids << current_employee_master.id if current_employee_master.present?
    if current_login_email.present?
      ids.concat(EmployeeMaster.where("LOWER(TRIM(email_id)) = ?", current_login_email).pluck(:id))
    end

    @current_approval_employee_ids = ids.compact.uniq
  end

  def employee_matches_current_login?(employee)
    return false unless employee

    current_approval_employee_ids.include?(employee.id) ||
      employee.email_id.to_s.strip.downcase == current_login_email
  end

  def approval_actor_for(record = nil)
    case record
    when ApprovalRequest
      matched_step = record.approval_steps.includes(:employee_master).detect do |step|
        employee_matches_current_login?(step.employee_master)
      end
      return matched_step.employee_master if matched_step.present?
    when QuotationProposal
      step_scope = record.approval_request.present? ? record.approval_request.approval_steps.includes(:employee_master) : record.committee_steps.includes(:employee_master)
      matched_step = step_scope.detect do |step|
        employee_matches_current_login?(step.employee_master)
      end
      return matched_step.employee_master if matched_step&.employee_master.present?
    end

    return current_employee_master if current_employee_master.present?
    return if current_login_email.blank?

    case record
    when ApprovalRequest
      record.approval_steps.includes(:employee_master).map(&:employee_master).find do |employee|
        employee&.email_id.to_s.strip.downcase == current_login_email
      end
    when QuotationProposal
      step_scope = record.approval_request.present? ? record.approval_request.approval_steps.includes(:employee_master) : record.committee_steps.includes(:employee_master)
      step_scope.map(&:employee_master).find do |employee|
        employee&.email_id.to_s.strip.downcase == current_login_email
      end
    else
      EmployeeMaster.find_by("LOWER(TRIM(email_id)) = ?", current_login_email)
    end
  end

  def finance_queue_access?
    return true if admin_user?

    senior_manager_finance?
  end

  def payment_advice_studio_access?
    return false unless current_user
    return true if senior_manager_finance?

    employee_name = current_employee_master&.name.to_s.strip.downcase
    return true if employee_name.include?("prabhjot")

    email = current_login_email
    local_part = email.split("@").first.to_s
    configured_emails = ENV.fetch("PAYMENT_ADVICE_ACCESS_EMAILS", "").split(",").map { |value| value.strip.downcase }.reject(&:blank?)

    configured_emails.include?(email) || %w[pdffinanace pdffinance pdfinance].include?(local_part)
  end

  def vendor_registration_maker?
    # Any employee login (with the menu right): registration now starts from the
    # unregistered vendors of the maker's own quotations, approved by Finance.
    admin_user? || current_employee_master.present?
  end

  # Any employee login (with the Quotation Proposal form menu right) may make a
  # quotation; its approval follows the approval channel of its theme. Being the
  # "Proposal Create" maker of a channel is no longer needed.
  def quotation_proposal_maker?
    admin_user? || current_employee_master.present?
  end


  private

  def paginate_scope(scope, per_page: 10)
    page = params[:page].to_i
    page = 1 if page < 1

    total_count = scope.count
    total_pages = [(total_count.to_f / per_page).ceil, 1].max
    page = [page, total_pages].min

    offset = (page - 1) * per_page
    records = scope.limit(per_page).offset(offset)
    pagination = {
      page: page,
      per_page: per_page,
      total_count: total_count,
      total_pages: total_pages,
      from: total_count.zero? ? 0 : offset + 1,
      to: [offset + per_page, total_count].min
    }

    [records, pagination]
  end

  def search_query
    params[:q].to_s.strip
  end

  def search_pattern
    "%#{ActiveRecord::Base.sanitize_sql_like(search_query.downcase)}%"
  end

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
    response.headers["Pragma"] = "no-cache"
    response.headers["Expires"] = "0"
  end

  def authorize_rbac_menu_access!
    return unless current_user

    menu_identifier = rbac_menu_identifier_for_current_request
    return if menu_identifier.blank?
    return if admin_user?

    owner_edit = controller_name.in?(OWNER_EDITABLE_CONTROLLERS) && action_name.in?(%w[edit update])
    if controller_name == "menu_permissions" || (RBAC_ADMIN_ONLY_ACTIONS.include?(action_name) && !owner_edit)
      redirect_to root_path, alert: "Only admin can edit or delete records."
      return
    end

    return if approval_assigned_record_view_request?
    return if own_record_view_request?
    return if rbac_menu_access_allowed?(menu_identifier)

    redirect_to root_path, alert: "You are not authorized to access this page."
  end

  def approval_assigned_record_view_request?
    return false unless current_approval_employee_ids.any?

    case controller_name
    when "vendor_registrations"
      return false unless action_name.in?(%w[show print])

      approval_request_for_record(VendorRegistration, params[:id])&.approval_steps&.any? do |step|
        step.reached? && employee_matches_current_login?(step.employee_master)
      end || false
    when "quotation_proposals"
      return agreement_approver_for_quotation?(params[:id]) if action_name == "agreement"
      return false unless action_name.in?(%w[show quotation_print comparison_print thematic_head_decision send_to_vendors])
      return true if thematic_head_for_quotation?(params[:id])
      return false if action_name.in?(%w[thematic_head_decision send_to_vendors])
      return true if committee_member_of_sent_quotation?(params[:id])

      approval_request_for_record(QuotationProposal, params[:id])&.approval_steps&.any? do |step|
        step.reached? && employee_matches_current_login?(step.employee_master)
      end || false
    else
      false
    end
  end

  # A maker opens the quotations and vendor registrations they created, also
  # without RBAC rows (every employee can be a maker).
  def own_record_view_request?
    return false unless current_employee_master

    case controller_name
    when "quotation_proposals"
      action_name.in?(%w[show select_vendor]) && QuotationProposal.where(id: params[:id], user_id: current_user.id).exists?
    when "vendor_registrations"
      action_name.in?(%w[show print]) && VendorRegistration.where(id: params[:id], user_id: current_user.id).exists?
    when "vendor_registration_invitations"
      # set_invitation finds only the login's own invitations.
      action_name == "show"
    else
      false
    end
  end

  # The Thematic Head a maker sent the quotation to may open it and decide its
  # route even without quotation menu rights.
  def thematic_head_for_quotation?(record_id)
    quotation_proposal = QuotationProposal.find_by(id: record_id)
    quotation_proposal.present? &&
      quotation_proposal.thematic_head_requested_at.present? &&
      quotation_proposal.thematic_head?(current_approval_employee_ids)
  end

  # Committee members review a quotation once it reaches the vendors, also
  # when the Thematic Head sent it Without Committee approval first.
  def committee_member_of_sent_quotation?(record_id)
    quotation_proposal = QuotationProposal.find_by(id: record_id)
    return false if quotation_proposal.blank? || quotation_proposal.sent_to_vendors_at.blank?

    quotation_proposal.committee_steps.where(employee_master_id: current_approval_employee_ids).exists?
  end

  # Stop dam / earthen dam agreement: the COO it was sent to may open it.
  def agreement_approver_for_quotation?(record_id)
    ApprovalRequest.joins(:approval_steps)
      .where(approvable_type: "QuotationProposalVendor", form_name: QuotationProposalVendor::AGREEMENT_FORM_NAME,
             approvable_id: QuotationProposalVendor.where(quotation_proposal_id: record_id).select(:id),
             approval_steps: { employee_master_id: current_approval_employee_ids })
      .exists?
  end

  def approval_request_for_record(record_class, record_id)
    return if record_id.blank?

    record_class
      .includes(approval_request: { approval_steps: :employee_master })
      .find_by(id: record_id)
      &.approval_request
  end

  def rbac_menu_identifier_for_current_request
    mapping = RBAC_MENU_BY_CONTROLLER[controller_name]

    case mapping
    when Hash
      mapping[action_name] || mapping["default"]
    else
      mapping
    end
  end

  def rbac_menu_access_allowed?(identifier)
    return true if identifier.blank?
    return true if identifier == "dashboard"
    return finance_queue_access? if identifier == "payment_advice_queue"
    return payment_advice_studio_access? if identifier == "payment_advice_studio"

    employee = current_employee_master
    return false unless employee
    return true if every_employee_menu?(identifier)

    return false if role_menu_permissions.empty?

    case identifier
    when "office_category_main"
      role_menu_any_viewable?(%w[office_category_master office_category_name office_pmu office_fco office_to])
    when "office_category_master"
      role_menu_any_viewable?(%w[office_category_master office_pmu office_fco office_to])
    when "office_category_name"
      role_menu_any_viewable?(%w[office_category_name office_pmu office_fco office_to])
    when "vendor_registration_main"
      role_menu_any_viewable?(%w[vendor_registration vendor_registration_list])
    when "quotation_proposal_main"
      role_menu_any_viewable?(%w[quotation_proposal_form quotation_proposal_list]) || finance_queue_access?
    when "assets"
      role_menu_any_viewable?(%w[assets quotation_proposal_form quotation_proposal_list])
    else
      role_menu_viewable?(identifier)
    end
  end

  def approval_form_maker?(form_names)
    return true if admin_user?

    employee_ids = current_approval_employee_ids
    return false if employee_ids.blank?

    ApprovalChannel.where(form_name: Array(form_names))
      .joins(:approval_channel_steps)
      .where(approval_channel_steps: { to_responsible_user_id: employee_ids })
      .where("LOWER(TRIM(approval_channel_steps.current_action)) = ?", "proposal create")
      .exists?
  end

  def can_manage_rbac_menu_records?
    admin_user?
  end

  def require_payment_advice_studio_access!
    return if payment_advice_studio_access?

    respond_to do |format|
      format.html { redirect_to root_path, alert: "Payment Advice is available only for the finance login." }
      format.json { render json: { error: "Payment Advice is available only for the finance login." }, status: :forbidden }
    end
  end

  # Senior Manager Finance, PD Finance ... (see EmployeeMaster::FINANCE_HEAD_DESIGNATIONS).
  def senior_manager_finance?
    current_employee_master&.finance_head? || false
  end

  def configure_permitted_parameters
    devise_parameter_sanitizer.permit(:sign_up, keys: [:role])
  end
end
