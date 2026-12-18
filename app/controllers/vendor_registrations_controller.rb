class VendorRegistrationsController < ApplicationController
  before_action :set_vendor_registration, only: %i[ show print edit update destroy ]
  before_action :ensure_vendor_owner_or_admin_view_access!, only: %i[show print]
  before_action :ensure_vendor_owner_access!, only: %i[edit update destroy]
  before_action :authorize_vendor_registration_maker_access!, only: %i[index new create send_for_approval registration_link]
  before_action :ensure_vendor_registration_change_allowed!, only: %i[edit update]
  before_action :ensure_vendor_registration_editable!, only: %i[edit update]
  before_action :set_current_stakeholder_category

  # GET /vendor_registrations or /vendor_registrations.json
  def index
    sync_vendor_approval_requests!

    base_scope = VendorRegistration.includes(
      :stakeholder_category,
      :registration_type,
      :firm,
      :state,
      :district,
      :block,
      approval_request: :approval_steps
    )

    # Unregistered vendors of quotations up to 50K are not registrations yet.
    base_scope = base_scope.registered

    if admin_user?
      @vendor_registrations = base_scope.order(created_at: :desc)
    else
      @vendor_registrations = base_scope.where(user_id: current_user.id).order(created_at: :desc)
    end

  end

  def list
    sync_vendor_approval_requests!

    base_scope = VendorRegistration.includes(
      :stakeholder_category,
      :registration_type,
      :firm,
      :state,
      :district,
      :block,
      approval_request: :approval_steps
    )

    if admin_user?
      @vendor_registrations = base_scope.joins(:approval_request).distinct.order(created_at: :desc)
    else
      own_ids = base_scope.where(user_id: current_user.id).joins(:approval_request).select(:id)
      involved_ids = if current_approval_employee_ids.any?
        VendorRegistration.joins(approval_request: :approval_steps)
          .where(approval_steps: { employee_master_id: current_approval_employee_ids, status: ApprovalStep::REACHED_STATUSES })
          .select(:id)
      else
        VendorRegistration.none.select(:id)
      end

      @vendor_registrations = base_scope.where(id: own_ids)
        .or(base_scope.where(id: involved_ids))
        .or(base_scope.where(id: self_registered_ids_for_maker))
        .or(base_scope.where(id: approved_vendor_ids))
        .distinct
        .order(created_at: :desc)
    end
  end

  # POST /vendor_registrations/send_for_approval
  def send_for_approval
    vendor_ids = if params[:id].present?
      [params[:id]]
    else
      Array(params[:vendor_registration_ids]).reject(&:blank?)
    end

    if vendor_ids.present?
      sent_count = 0
      failed_count = 0

      VendorRegistration.where(id: vendor_ids).each do |vendor|
        next unless vendor.user_id == current_user.id
        next if vendor.approval_request.present?

        approval_request = ApprovalRequestBuilder.create_for!(vendor, form_name: "Vendor Registration")
        approval_request.present? ? sent_count += 1 : failed_count += 1
      end

      if sent_count.positive? && failed_count.zero?
        redirect_to list_vendor_registrations_path, notice: "Selected Vendor Registrations sent for approval successfully."
      elsif sent_count.positive?
        redirect_to list_vendor_registrations_path, alert: "#{sent_count} registration(s) sent for approval, but #{failed_count} could not be mapped to a valid approval channel."
      else
        redirect_to vendor_registrations_path, alert: "No approval request was created. Please check Theme, Stakeholder, and Approval Channel steps."
      end
    else
      redirect_to vendor_registrations_path, alert: "No Vendor Registrations were selected."
    end
  end

  # GET /vendor_registrations/1 or /vendor_registrations/1.json
  def show
    @vendor_registration.approval_request&.ensure_channel_steps_synced!
  end

  # Printable vendor registration form (A4), opened from the details page.
  def print
    render :print, layout: "print"
  end

  # GET /vendor_registrations/new
  # Vendors are registered from the unregistered vendors added on quotations
  # (?provisional_id=): the form opens with that vendor's name and mobile, and
  # saving completes the same record. Only an admin opens an empty form.
  def new
    @provisional_source = registrable_provisional_vendors.find_by(id: params[:provisional_id]) if params[:provisional_id].present?
    unless @provisional_source || admin_user?
      redirect_to vendor_registrations_path, alert: "Choose an unregistered vendor from your quotations to register it."
      return
    end

    @vendor_registration = VendorRegistration.new
    if @provisional_source
      @vendor_registration.assign_attributes(vendor_name: @provisional_source.vendor_name, firm_name: @provisional_source.firm_name,
                                             mobile_no: @provisional_source.mobile_no, theme_ids: @provisional_source.theme_ids,
                                             stakeholder_category_id: @provisional_source.stakeholder_category_id)
    end
    @vendor_registration.stakeholder_category ||= @current_stakeholder_category if @current_stakeholder_category.present?
    load_form_collections
    @vendor_registration.vendor_bank_masters.build if @vendor_registration.vendor_bank_masters.empty?
  end

  # Sends the registration link (SMS) to an unregistered vendor of a quotation
  # and opens the link page (copy / open / QR), so the maker can share it too.
  def registration_link
    vendor = registrable_provisional_vendors.find_by(id: params[:provisional_id])
    unless vendor
      redirect_to vendor_registrations_path, alert: "Choose an unregistered vendor from your quotations."
      return
    end

    invitation = VendorRegistrationInvitation.where(vendor_registration: vendor).order(:created_at).last ||
      VendorRegistrationInvitation.create!(mobile_no: vendor.mobile_no, vendor_registration: vendor, user: current_user,
                                           stakeholder_category_id: vendor.stakeholder_category_id, status: "draft")
    begin
      invitation.send_registration_link!
      redirect_to vendor_registration_invitation_path(invitation), notice: "Registration link sent to #{vendor.display_name} (#{vendor.mobile_no}). You can also copy it below."
    rescue VendorRegistrationInvitation::SmsDeliveryError => error
      redirect_to vendor_registration_invitation_path(invitation), alert: "SMS could not be sent (#{error.message}). Copy the link below and share it."
    end
  end

  # GET /vendor_registrations/1/edit
  def edit
    load_form_collections
    @vendor_registration.vendor_bank_masters.build if @vendor_registration.vendor_bank_masters.empty?
  end

  # POST /vendor_registrations or /vendor_registrations.json
  def create
    permitted_params = vendor_registration_params
    enforce_current_stakeholder_category!(permitted_params)
    # Registering a vendor already added to a quotation as unregistered
    # completes that record, so the quotation keeps the same vendor. Only an
    # admin registers a vendor that is on no quotation.
    source = registrable_provisional_vendors.find_by(id: params[:provisional_id]) if params[:provisional_id].present?
    source ||= provisional_vendor_for(permitted_params[:mobile_no])
    unless source || admin_user?
      redirect_to vendor_registrations_path, alert: "Choose an unregistered vendor from your quotations to register it."
      return
    end
    permitted_params[:mobile_no] = source.mobile_no if source
    @provisional_source = source
    @vendor_registration = source || VendorRegistration.new
    @vendor_registration.assign_attributes(permitted_params.except(:document_uploads))
    @vendor_registration.provisional = false
    @vendor_registration.incoming_document_files = permitted_params[:document_uploads]
    @vendor_registration.user ||= current_user
    @vendor_registration.submitted_at ||= Time.current
    @vendor_registration.submitted_ip ||= request.remote_ip

    respond_to do |format|
      if @vendor_registration.save
        ApprovalRequestBuilder.create_for!(@vendor_registration, form_name: "Vendor Registration")
        format.html { redirect_to vendor_registrations_path, notice: "Vendor registration was successfully created." }
        format.json { render :show, status: :created, location: @vendor_registration }
      else
        load_form_collections
        format.html { render :new, status: :unprocessable_entity }
        format.json { render json: @vendor_registration.errors, status: :unprocessable_entity }
      end
    end
  end

  # PATCH/PUT /vendor_registrations/1 or /vendor_registrations/1.json
  def update
    permitted_params = vendor_registration_params
    enforce_current_stakeholder_category!(permitted_params)
    @vendor_registration.incoming_document_files = permitted_params[:document_uploads]
    was_returned = @vendor_registration.approval_request&.employee_return_pending?

    respond_to do |format|
      if @vendor_registration.update(permitted_params.except(:document_uploads))
        @vendor_registration.approval_request&.resubmit_after_return! if was_returned

        notice_message = if was_returned
          "Vendor registration was updated and sent back for approval."
        else
          "Vendor registration was successfully updated."
        end

        format.html { redirect_to vendor_registrations_path, notice: notice_message, status: :see_other }
        format.json { render :show, status: :ok, location: @vendor_registration }
      else
        load_form_collections
        format.html { render :edit, status: :unprocessable_entity }
        format.json { render json: @vendor_registration.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /vendor_registrations/1 or /vendor_registrations/1.json
  def destroy
    destroyed = if admin_user?
      destroy_vendor_registration_as_admin!
    else
      @vendor_registration.destroy
    end

    if destroyed
      respond_to do |format|
        format.html { redirect_to vendor_registrations_path, notice: "Vendor registration was successfully destroyed.", status: :see_other }
        format.json { head :no_content }
      end
    else
      message = @vendor_registration.errors.full_messages.to_sentence.presence || "Vendor registration could not be deleted."

      respond_to do |format|
        format.html { redirect_to vendor_registrations_path, alert: message, status: :see_other }
        format.json { render json: { error: message }, status: :unprocessable_entity }
      end
    end
  rescue ActiveRecord::InvalidForeignKey
    message = admin_user? ? "Vendor registration could not be deleted because one or more linked records still exist." : "Vendor registration cannot be deleted because it is already linked to quotation proposals."

    respond_to do |format|
      format.html { redirect_to vendor_registrations_path, alert: message, status: :see_other }
      format.json { render json: { error: message }, status: :unprocessable_entity }
    end
  end

  private
    # Approved vendors can be used by everyone, whichever maker or stakeholder
    # registered them, so they are listed and viewable for all logins.
    # Vendors still in approval stay with their maker and the approvers.
    # Unregistered vendors on quotations that this login may register: those
    # on its own quotations (an admin: all).
    def registrable_provisional_vendors
      scope = VendorRegistration.where(provisional: true).joins(:quotation_proposals).distinct
      admin_user? ? scope : scope.where(quotation_proposals: { user_id: current_user.id })
    end
    helper_method :registrable_provisional_vendors

    def provisional_vendor_for(mobile_no)
      mobile = mobile_no.to_s.gsub(/\D/, "").last(10)
      return if mobile.blank?

      VendorRegistration.where(provisional: true)
        .where("RIGHT(REGEXP_REPLACE(COALESCE(mobile_no, ''), '[^0-9]', '', 'g'), 10) = ?", mobile)
        .order(:id).first
    end

    def approved_vendor_ids
      VendorRegistration.joins(:approval_request)
        .where(approval_requests: { status: "approved" })
        .select(:id)
    end

    # Vendors who registered themselves from the public /vr page belong to no
    # maker. They are shown to the Vendor Registration makers whose approval
    # channel has the same stakeholder and theme (a channel without a theme
    # covers every theme of its stakeholder).
    def self_registered_ids_for_maker
      employee_ids = current_approval_employee_ids
      return VendorRegistration.none.select(:id) if employee_ids.blank?

      channels = ApprovalChannel.where(form_name: "Vendor Registration")
        .joins(:approval_channel_steps)
        .where(approval_channel_steps: { to_responsible_user_id: employee_ids })
        .where("LOWER(TRIM(approval_channel_steps.current_action)) = ?", "proposal create")
        .distinct
        .pluck(:stakeholder_category_id, :theme_id)
      return VendorRegistration.none.select(:id) if channels.empty?

      matches = channels.map do |stakeholder_id, theme_id|
        scope = VendorRegistration.where(user_id: nil)
        scope = scope.where(stakeholder_category_id: stakeholder_id) if stakeholder_id.present?
        scope = scope.where(id: VendorRegistrationTheme.where(theme_id: theme_id).select(:vendor_registration_id)) if theme_id.present?
        scope
      end
      matches.reduce { |combined, scope| combined.or(scope) }.joins(:approval_request).select(:id)
    end

    # Use callbacks to share common setup or constraints between actions.
    def set_vendor_registration
      @vendor_registration = VendorRegistration.find(params.expect(:id))
    end

    def destroy_vendor_registration_as_admin!
      VendorRegistration.transaction do
        QuotationProposal.where(selected_vendor_registration_id: @vendor_registration.id).update_all(selected_vendor_registration_id: nil, updated_at: Time.current)
        QuotationVendorOtp.where(vendor_registration_id: @vendor_registration.id).find_each(&:destroy!)
        QuotationVendorDispatch.where(vendor_registration_id: @vendor_registration.id).find_each(&:destroy!)
        VendorRegistrationInvitation.where(vendor_registration_id: @vendor_registration.id).update_all(vendor_registration_id: nil, updated_at: Time.current)
        QuotationProposalVendor.where(vendor_registration_id: @vendor_registration.id).find_each(&:destroy!)
        @vendor_registration.destroy!
      end

      true
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed
      false
    end

    # Only allow a list of trusted parameters through.
    def vendor_registration_params
      permitted_params = params.require(:vendor_registration).permit(
        :stakeholder_category_id, :registration_type_id, :firm_name, :firm_id, :vendor_name, :firm_type, :gst_no, :pan_no,
        :email, :mobile_no, :address, :state_id, :district_id, :block_id, :pin_no, :contact_person_name,
        :contact_person_designation, :msme, :msme_number, :company_status, :firm_profile, :business_description,
        :msme_certificate, :pan_document, :aadhar_document, :establishment_certificate,
        document_uploads: {},
        vendor_bank_masters_attributes: [:id, :bank_name, :bank_address, :ifsc_code, :account_number, :account_type, :cancelled_cheque, :_destroy],
        theme_ids: [], product_ids: [], product_variety_ids: []
      )

      %i[theme_ids product_ids product_variety_ids].each do |association_key|
        permitted_params[association_key] = Array(permitted_params[association_key]).reject(&:blank?)
      end

      permitted_params[:document_uploads] = permitted_params[:document_uploads].to_h if permitted_params[:document_uploads].present?

      permitted_params
    end

    def load_form_collections
      @stakeholder_categories =
        if admin_user? || @current_stakeholder_category.blank?
          StakeholderCategory.order(:name)
        else
          StakeholderCategory.where(id: @current_stakeholder_category.id)
        end
      @registration_types = RegistrationType.order(:name)
      @firms = Firm.order(:name)
      @document_masters = DocumentMaster.includes(:firm).order(:name)
      @states = State.order(:name)
      @districts = District.includes(:state).order(:name)
      @blocks = Block.includes(district: :state).order(:name)
      @district_filter_data = @districts.map do |district|
        { id: district.id, name: district.name, state_id: district.state_id }
      end
      @block_filter_data = @blocks.map do |block|
        { id: block.id, name: block.name, district_id: block.district_id, state_id: block.district&.state_id }
      end
      @themes = Theme.includes(products: :product_varieties).order(:name)
      @products = Product.includes(:theme).order(:name)
      @product_varieties = ProductVariety.includes(product: :theme).order(:name)
    end

    def ensure_vendor_registration_editable!
      return if admin_user? || @vendor_registration.user_id == current_user.id

      redirect_to vendor_registration_path(@vendor_registration), alert: "You are not authorized to edit this vendor registration."
    end

    # Admins may still correct an approved registration; the maker may not.
    def ensure_vendor_registration_change_allowed!
      return if admin_user? || !@vendor_registration.approval_locked?

      redirect_to vendor_registration_path(@vendor_registration),
                  alert: "Approved vendor registrations cannot be edited or deleted."
    end

    def ensure_vendor_owner_or_admin_view_access!
      return if admin_user?
      return if @vendor_registration.user_id == current_user.id
      return if @vendor_registration.approval_request&.approval_steps&.any? { |step| step.reached? && employee_matches_current_login?(step.employee_master) }
      return if @vendor_registration.user_id.nil? && self_registered_ids_for_maker.where(id: @vendor_registration.id).exists?
      return if approved_vendor_ids.where(id: @vendor_registration.id).exists?

      redirect_to list_vendor_registrations_path, alert: "You are not authorized to view this vendor registration."
    end

    def ensure_vendor_owner_access!
      return if admin_user? || @vendor_registration.user_id == current_user.id

      redirect_to list_vendor_registrations_path, alert: "Only the creator can perform this action on the vendor registration."
    end

    def authorize_vendor_registration_maker_access!
      return if vendor_registration_maker?

      redirect_to list_vendor_registrations_path,
                  alert: "Only the Proposal Create maker can create vendor registrations or send vendor registration links."
    end

    def sync_vendor_approval_requests!
      # Approved/rejected requests are final, so only open workflows are re-synced.
      ApprovalRequest.sync_scope!(
        ApprovalRequest.includes(:approval_channel, :approvable, :approval_steps)
          .where(form_name: "Vendor Registration").active_workflow
      )
    end

    def sync_approval_request_steps(vendor_registrations)
      vendor_registrations.each do |vendor_registration|
        vendor_registration.approval_request&.ensure_channel_steps_synced!
      end
    end

    def set_current_stakeholder_category
      @current_stakeholder_category = current_employee_master&.stakeholder_category
    end

    def enforce_current_stakeholder_category!(permitted_params)
      return if admin_user?
      return if @current_stakeholder_category.blank?

      permitted_params[:stakeholder_category_id] = @current_stakeholder_category.id
    end
end
