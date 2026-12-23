require "test_helper"

# The same vendor is never registered twice, by any route: the blank form,
# a registration link, or an unregistered vendor of a quotation. The mobile
# (with or without +91 / 0), PAN or GST of another registration is refused.
class NoDuplicateVendorTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "Dup Stakeholder")
    @theme = Theme.create!(name: "Dup Theme", stakeholder_category: @stakeholder)
    @product = Product.create!(name: "Dup Seed", theme: @theme)
    @state = State.create!(name: "Dup State", code: "DP")
    @district = District.create!(name: "Dup District", state: @state)
    @block = Block.create!(name: "Dup Block", district: @district)
    @maker = EmployeeMaster.create!(name: "Dup Maker", employee_code: "DUP-MK", email_id: "dup-mk@example.com",
                                    designation: "Procurement Maker", stakeholder_category: @stakeholder, user_type: "User")
    @finance = EmployeeMaster.create!(name: "Dup Finance", employee_code: "DUP-FIN", email_id: "dup-fin@example.com",
                                      designation: "Senior Manager Finance", stakeholder_category: @stakeholder, user_type: "User")
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: @stakeholder, theme: @theme)
    channel.approval_channel_steps.build(current_action: "Approval", previous_action: "NA", step_number: 1, to_responsible_user: @finance)
    channel.save!
    @user = User.find_by!(email: @maker.email_id)

    @registered = VendorRegistration.new(full_attrs("9876511111", pan: "AAHCS1111F", gst: "23AAHCS1111F1Z5"))
    @registered.save!(validate: false)
    sign_in @user
  end

  test "the blank form refuses the mobile of a registered vendor, also with +91" do
    assert_no_difference -> { VendorRegistration.count } do
      post vendor_registrations_url, params: { vendor_registration: full_params("+91 98765 11111") }
    end
    assert_response :unprocessable_entity
    # Shown for a few seconds (auto-dismissing flash).
    assert_select ".alert-danger[data-auto-dismiss-flash='true']", text: "Duplicate vendor: this vendor is already registered as #{@registered.duplicate_label} " \
                                                                      "(same mobile number, status: Not sent for approval). A vendor can be registered only once."
    assert_match "Mobile no is already registered (duplicate)", response.body
  end

  test "the blank form refuses the PAN or GST of a registered vendor" do
    assert_no_difference -> { VendorRegistration.count } do
      post vendor_registrations_url, params: { vendor_registration: full_params("9876522222", pan: "AAHCS1111F") }
    end
    assert_match(/Pan no is already registered \(duplicate\)/i, response.body)
    assert_select ".alert-danger[data-auto-dismiss-flash='true']", text: /Duplicate vendor: .*\(same PAN,/

    assert_no_difference -> { VendorRegistration.count } do
      post vendor_registrations_url, params: { vendor_registration: full_params("9876522222", gst: "23AAHCS1111F1Z5") }
    end
    assert_match(/Gst no is already registered \(duplicate\)/i, response.body)
    assert_select ".alert-danger[data-auto-dismiss-flash='true']", text: /Duplicate vendor: .*\(same GST,/

    assert_difference -> { VendorRegistration.count }, 1 do
      post vendor_registrations_url, params: { vendor_registration: full_params("9876522222") }
    end
  end

  test "no registration link to the mobile of a registered vendor" do
    assert_no_difference -> { VendorRegistrationInvitation.count } do
      post vendor_registration_invitations_url, params: { vendor_registration_invitation: { mobile_no: "09876511111" } }
    end
    assert_select ".alert-danger[data-auto-dismiss-flash='true']", text: /Duplicate vendor: mobile 9876511111 is already registered as #{Regexp.escape(@registered.duplicate_label)}.*No new registration link is needed/
  end

  test "a link registration to an unregistered vendor's mobile completes that vendor" do
    provisional = VendorRegistration.create_provisional!(vendor_name: "Dup Provisional", firm_name: "", mobile_no: "9876533333",
                                                         user: @user, theme: @theme)
    invitation = QuotationVendorSmsGateway.stub(:send_vendor_registration_link, true) do
      post vendor_registration_invitations_url, params: { vendor_registration_invitation: { mobile_no: "9876533333" } }
      VendorRegistrationInvitation.order(:id).last
    end
    sign_out :user
    invitation.update_columns(otp_code: "123456", otp_expires_at: 5.minutes.from_now)
    post verify_vendor_registration_invitation_otp_url(invitation.token), params: { otp_code: "123456" }

    assert_no_difference -> { VendorRegistration.count } do
      post register_vendor_registration_invitation_url(invitation.token), params: { vendor_registration: full_params("9876533333", pan: "AAHCS3333F", gst: "23AAHCS3333F1Z5") }
    end
    assert_not provisional.reload.provisional?
    assert_equal "AAHCS3333F", provisional.pan_no
  end

  test "a quotation's unregistered vendor with a registered mobile is the registered vendor" do
    assert_equal @registered, VendorRegistration.create_provisional!(vendor_name: "Again", firm_name: "", mobile_no: "+919876511111",
                                                                     user: @user, theme: @theme)
  end

  test "older duplicates already saved can still be edited" do
    older = VendorRegistration.new(full_attrs("9876544444", pan: "AAHCS1111F", gst: nil))
    older.save!(validate: false)
    older.contact_person_name = "Changed"
    older.validate
    assert_empty older.errors[:pan_no]
    assert_empty older.errors[:mobile_no]
  end

  private

  def full_attrs(mobile, pan:, gst:)
    { stakeholder_category: @stakeholder, firm_name: "Dup Firm #{mobile}", vendor_name: "Dup Vendor #{mobile}", firm_type: "Company",
      gst_no: gst, pan_no: pan, email: "dup#{mobile}@example.com", mobile_no: mobile, address: "Road", state: @state,
      district: @district, block: @block, pin_no: "462001", contact_person_name: "Dup", contact_person_designation: "Owner",
      company_status: "Active", firm_profile: "Profile", business_description: "Business", user: @user, submitted_at: Time.current }
  end

  def full_params(mobile, pan: "AAHCS2222F", gst: "23AAHCS2222F1Z5")
    words = "We supply quality certified seeds and farm inputs to farmers and organisations across the district with timely delivery and support."
    cheque = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4 cheque"), "application/pdf", original_filename: "cheque.pdf")
    {
      stakeholder_category_id: @stakeholder.id, firm_name: "New Firm", vendor_name: "New Vendor", firm_type: "Company",
      gst_no: gst, pan_no: pan, email: "new#{mobile.gsub(/\D/, '')}@example.com", mobile_no: mobile, address: "Main road",
      state_id: @state.id, district_id: @district.id, block_id: @block.id, pin_no: "462001", contact_person_name: "New",
      contact_person_designation: "Owner", msme: "false", company_status: "Active", firm_profile: words, business_description: words,
      theme_ids: [@theme.id], product_ids: [@product.id],
      vendor_bank_masters_attributes: { "0" => { bank_name: "State Bank", account_type: "Current", account_number: "1234567890",
                                                 ifsc_code: "SBIN0001234", bank_address: "Bhopal", cancelled_cheque: cheque } }
    }
  end
end
