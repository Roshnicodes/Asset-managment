class VendorRegistrationInvitationsController < ApplicationController
  skip_before_action :authenticate_user!, only: %i[public_start public_lookup public_show send_otp verify_otp register]
  before_action :set_current_stakeholder_category, only: %i[new create]
  before_action :authorize_vendor_registration_maker_access!, only: %i[new create resend]
  before_action :set_invitation, only: %i[show resend]
  before_action :set_public_invitation, only: %i[public_show send_otp verify_otp register]
  layout :layout_for_action

  def new
    @invitation = VendorRegistrationInvitation.new
  end

  def create
    @invitation = VendorRegistrationInvitation.new(invitation_params)
    @invitation.user = current_user
    @invitation.stakeholder_category ||= @current_stakeholder_category

    if @invitation.save
      begin
        maker_copy = @invitation.send_registration_link!
        redirect_to vendor_registration_invitation_path(@invitation), invite_sent_flash("Vendor registration SMS invite has been sent successfully.", maker_copy)
      rescue VendorRegistrationInvitation::SmsDeliveryError => error
        redirect_to vendor_registration_invitation_path(@invitation), alert: error.message
      end
    else
      flash.now[:alert] = @invitation.duplicate_message if @invitation.duplicate_message
      render :new, status: :unprocessable_entity
    end
  end

  def show
  end

  def resend
    maker_copy = @invitation.send_registration_link!
    redirect_to vendor_registration_invitation_path(@invitation), invite_sent_flash("Vendor registration SMS invite has been sent again.", maker_copy)
  rescue VendorRegistrationInvitation::SmsDeliveryError => error
    redirect_to vendor_registration_invitation_path(@invitation), alert: error.message
  end

  def public_start
    token = vendor_registration_query_token
    return if token.blank?

    invitation = VendorRegistrationInvitation.find_by(token: token)
    if invitation.present?
      redirect_to public_vendor_registration_invitation_path(invitation.token)
    else
      render :invalid_link, status: :not_found
    end
  end

  def public_lookup
    mobile_no = normalized_mobile_no(params[:mobile_no])
    existing_registration = VendorRegistration.with_mobile(mobile_no).order(:id).first
    @invitation = invitation_for_public_access(mobile_no, existing_registration)

    @invitation.send_new_otp!
    notice_message = if existing_registration.present?
      "This mobile number is already registered. An OTP has been sent so you can update your vendor details."
    else
      "An OTP has been sent to your mobile number."
    end
    redirect_to public_vendor_registration_invitation_path(@invitation.token, skip_auto_otp: 1), notice: notice_message
  rescue VendorRegistrationInvitation::SmsDeliveryError => error
    redirect_to start_vendor_registration_invitation_path, alert: error.message
  end

  def public_show

    @invitation.mark_opened!
    prepare_public_registration_form if invitation_access_allowed?
    auto_send_otp_if_needed! unless invitation_access_allowed?
  end

  def send_otp
    @invitation.send_new_otp!
    redirect_to public_vendor_registration_invitation_path(@invitation.token, skip_auto_otp: 1), notice: "A new OTP has been sent to your mobile number."
  rescue VendorRegistrationInvitation::SmsDeliveryError => error
    redirect_to public_vendor_registration_invitation_path(@invitation.token, skip_auto_otp: 1), alert: error.message
  end

  def verify_otp
    if @invitation.verify_otp!(params[:otp_code])
      mark_invitation_access_verified!
      redirect_to public_vendor_registration_invitation_path(@invitation.token, verified: 1), notice: "OTP verified successfully. You can now complete vendor registration."
    else
      flash.now[:alert] = "Invalid or expired OTP. Please request a new OTP."
      render :public_show, status: :unprocessable_entity
    end
  end

  def register

    unless invitation_access_allowed?
      redirect_to public_vendor_registration_invitation_path(@invitation.token), alert: "Your OTP session has expired. Please request and verify a new OTP."
      return
    end

    # The mobile number is never taken from the public form: it is the
    # OTP-verified number for a new vendor and stays unchanged for an existing one.
    permitted_params = vendor_registration_params.except(:mobile_no)
    existing_vendor = @invitation.vendor_registration.present?
    # A link to a mobile that is an unregistered vendor of a quotation completes
    # that vendor, so it is not registered twice.
    @vendor_registration = @invitation.vendor_registration ||
      VendorRegistration.where(provisional: true).with_mobile(@invitation.mobile_no).order(:id).first ||
      VendorRegistration.new
    @vendor_registration.assign_attributes(permitted_params.except(:document_uploads))
    @vendor_registration.user ||= @invitation.user
    # An existing registration keeps its registered number; a new one takes the
    # number that was verified by OTP.
    @vendor_registration.mobile_no = @invitation.mobile_no unless existing_vendor
    @vendor_registration.incoming_document_files = permitted_params[:document_uploads]
    @vendor_registration.submitted_at ||= Time.current
    @vendor_registration.submitted_ip ||= request.remote_ip
    # An unregistered vendor of a quotation up to 50K becomes a full registration.
    @vendor_registration.provisional = false

    if @vendor_registration.valid?
      VendorRegistration.transaction do
        @vendor_registration.save!
        if existing_vendor && @vendor_registration.approval_request.present?
          @vendor_registration.approval_request.restart_after_revision!
        else
          ApprovalRequestBuilder.create_direct_finance_for_vendor_invitation!(@vendor_registration)
        end
        @invitation.update!(vendor_registration: @vendor_registration, status: "registered")
      end
      @registration_revised = existing_vendor
      render :success
    else
      flash.now[:alert] = @vendor_registration.duplicate_message if @vendor_registration.duplicate_message
      load_form_collections
      @vendor_registration.vendor_bank_masters.build if @vendor_registration.vendor_bank_masters.empty?
      render :public_show, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordNotFound => error
    load_form_collections
    @vendor_registration ||= VendorRegistration.new(vendor_registration_params.except(:document_uploads))
    @vendor_registration.vendor_bank_masters.build if @vendor_registration.vendor_bank_masters.empty?
    @vendor_registration.errors.add(:base, error.message)
    render :public_show, status: :unprocessable_entity
  end

  private

  def invite_sent_flash(message, maker_copy)
    case maker_copy
    when :sent
      { notice: "#{message} A copy of the link was also sent to your mobile number." }
    when :failed
      { alert: "#{message} The copy to your mobile number could not be sent." }
    else
      { alert: "#{message} No copy was sent to you because your mobile number is missing in Employee Master." }
    end
  end

  # One mobile number maps to exactly one vendor registration. A vendor that has
  # already registered reuses the invitation linked to that registration so the
  # OTP flow reopens their existing details for editing.
  def invitation_for_public_access(mobile_no, existing_registration)
    if existing_registration.present?
      # Only reuse an invitation for this same number, so the OTP reaches the
      # number the vendor typed and the registration keeps its own mobile.
      return VendorRegistrationInvitation
        .where(vendor_registration_id: existing_registration.id, mobile_no: mobile_no)
        .order(created_at: :desc)
        .first || VendorRegistrationInvitation.create!(
          mobile_no: mobile_no,
          status: "registered",
          vendor_registration: existing_registration,
          user: existing_registration.user,
          stakeholder_category_id: existing_registration.stakeholder_category_id
        )
    end

    VendorRegistrationInvitation
      .where(mobile_no: mobile_no, vendor_registration_id: nil)
      .order(created_at: :desc)
      .first || VendorRegistrationInvitation.create!(mobile_no: mobile_no, status: "draft")
  end

  def authorize_vendor_registration_maker_access!
    return if vendor_registration_maker?

    redirect_to list_vendor_registrations_path,
                alert: "Only the Proposal Create maker can send vendor registration links."
  end

  def set_invitation
    scope = admin_user? ? VendorRegistrationInvitation.all : VendorRegistrationInvitation.where(user_id: current_user.id)
    @invitation = scope.find(params[:id])
  end

  def set_public_invitation
    @invitation = VendorRegistrationInvitation.find_by!(token: params[:token])
    @stakeholder_category = @invitation.stakeholder_category
  rescue ActiveRecord::RecordNotFound
    render :invalid_link, status: :not_found
  end

  def invitation_params
    params.require(:vendor_registration_invitation).permit(:mobile_no, :stakeholder_category_id)
  end

  def normalized_mobile_no(mobile_no)
    digits = mobile_no.to_s.gsub(/\D+/, "")
    digits = digits.delete_prefix("0") if digits.length == 11 && digits.start_with?("0")
    digits = digits.delete_prefix("91") if digits.length == 12 && digits.start_with?("91")
    digits
  end

  def vendor_registration_query_token
    return params[:t] if params[:t].present?

    query_string = request.query_string.to_s
    return if query_string.blank? || query_string.include?("=") || query_string.include?("&")

    query_string
  end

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

  def prepare_public_registration_form
    @vendor_registration ||= @invitation.vendor_registration || VendorRegistration.new(mobile_no: @invitation.mobile_no, stakeholder_category: @invitation.stakeholder_category)
    @vendor_registration.vendor_bank_masters.build if @vendor_registration.vendor_bank_masters.empty?
    load_form_collections
  end

  def auto_send_otp_if_needed!
    return if params[:skip_auto_otp] == "1"
    return if @invitation.otp_code.present? && @invitation.otp_expires_at.present? && @invitation.otp_expires_at.future?

    @invitation.send_new_otp!
    flash.now[:notice] = "An OTP has been sent to your mobile number."
  rescue VendorRegistrationInvitation::SmsDeliveryError => error
    flash.now[:alert] = error.message
  end

  def invitation_access_allowed?
    session[session_key_for_invitation_access] == true && @invitation.access_open?
  end

  def mark_invitation_access_verified!
    session[session_key_for_invitation_access] = true
  end

  def session_key_for_invitation_access
    "vendor_registration_invitation_access_#{@invitation.id}"
  end

  def load_form_collections
    @stakeholder_categories = @invitation.stakeholder_category.present? ? StakeholderCategory.where(id: @invitation.stakeholder_category_id) : StakeholderCategory.order(:name)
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

  def set_current_stakeholder_category
    @current_stakeholder_category = current_employee_master&.stakeholder_category
  end

  def layout_for_action
    %w[public_start public_lookup public_show send_otp verify_otp register].include?(action_name) ? "public_qr" : "application"
  end
end
