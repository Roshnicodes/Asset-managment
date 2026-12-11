require "test_helper"

# A quotation's unregistered vendor that the maker registers through the
# Vendor Registration form (same mobile) is not sent a registration link.
class RegisteredVendorNoLinkTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "NoLink Stakeholder")
    @theme = Theme.create!(name: "NoLink Theme", stakeholder_category: @stakeholder)
    @product = Product.create!(name: "NoLink Seed", theme: @theme)
    @state = State.create!(name: "NoLink State", code: "NL")
    @district = District.create!(name: "NoLink District", state: @state)
    @block = Block.create!(name: "NoLink Block", district: @district)
    @unit = Unit.create!(name: "NoLink Unit")
    @maker = EmployeeMaster.create!(name: "NoLink Maker", employee_code: "NL-MK", email_id: "nl.maker@example.com",
                                    designation: "Procurement Maker", stakeholder_category: @stakeholder, user_type: "User")
    @finance = EmployeeMaster.create!(name: "NoLink Finance", employee_code: "NL-FIN", email_id: "nl.fin@example.com",
                                      designation: "Senior Manager Finance", stakeholder_category: @stakeholder, user_type: "User")
    %w[quotation_proposal_form quotation_proposal_main vendor_registration vendor_registration_main].each do |menu|
      MenuPermission.create!(stakeholder_category: @stakeholder, designation: "Procurement Maker", menu_identifier: menu, can_view: true)
    end
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: @stakeholder, theme: @theme)
    channel.approval_channel_steps.build(current_action: "Proposal Create", previous_action: "NA", step_number: 1, to_responsible_user: @maker)
    channel.save!
    @user = User.find_by!(email: @maker.email_id)

    @provisional = VendorRegistration.create_provisional!(vendor_name: "Ramu Traders", firm_name: "", mobile_no: "9876504444", user: @user, theme: @theme)
    @quotation = QuotationProposal.new(procurement_amount_bucket: "above_10k", proposal_end_date: Date.current + 7, remark: "r",
                                       subject: "No link quotation subject for test", theme: @theme, user: @user,
                                       workflow_status: "vendor_selected", vendor_rule_enforced: true)
    @quotation.save!(validate: false)
    item = @quotation.quotation_proposal_items.create!(item_name: "Seed", unit: @unit, quantity: 2, max_rate: 1000, remark: "Item")
    row = @quotation.quotation_proposal_vendors.create!(vendor_registration: @provisional, response_status: "responded")
    row.vendor_items.find_or_create_by!(quotation_proposal_item: item).update!(quoted_rate: 900, gst_percentage: 5)
    @quotation.update_columns(selected_vendor_registration_id: @provisional.id)
    sign_in @user
  end

  test "registering the same mobile completes the unregistered vendor; no link is sent" do
    assert @quotation.reload.selected_vendor_needs_registration_link?

    assert_no_difference -> { VendorRegistration.count } do
      post vendor_registrations_url, params: { vendor_registration: full_registration_params("9876504444") }
    end
    assert_redirected_to vendor_registrations_path, flash[:alert].to_s + response.body.scan(/app-form-error">([^<]+)/).flatten.join(" | ")
    vendor = @provisional.reload
    assert_not vendor.provisional?
    assert_equal "Ramu Traders Firm", vendor.firm_name
    assert_equal [@finance], vendor.approval_request.approval_steps.map(&:employee_master)

    @quotation.reload
    assert_equal vendor.id, @quotation.selected_vendor_registration_id
    assert @quotation.selected_vendor_registration_pending?
    assert_not @quotation.selected_vendor_needs_registration_link?

    get quotation_proposal_url(@quotation)
    assert_no_match "Send Registration Link", response.body
    assert_match "waiting for Finance approval", response.body

    QuotationVendorSmsGateway.stub(:send_vendor_registration_link, ->(*) { flunk "no SMS expected" }) do
      post send_vendor_registration_link_quotation_proposal_url(@quotation)
    end
    assert_match "No link was sent", flash[:notice]
  end

  test "a separate registration with the same mobile takes the unregistered vendor's place; no link" do
    registered = VendorRegistration.new(vendor_name: "Ramu Registered", firm_name: "Ramu Firm", mobile_no: "+91 98765 04444",
                                        stakeholder_category: @stakeholder, user: @user)
    registered.save!(validate: false)

    QuotationVendorSmsGateway.stub(:send_vendor_registration_link, ->(*) { flunk "no SMS expected" }) do
      post send_vendor_registration_link_quotation_proposal_url(@quotation)
    end
    assert_match "No registration link was sent", flash[:notice]
    assert_equal registered.id, @quotation.reload.selected_vendor_registration_id
    assert_equal [registered.id], @quotation.quotation_proposal_vendors.pluck(:vendor_registration_id)
  end

  test "a still unregistered vendor gets the link as before" do
    QuotationVendorSmsGateway.stub(:send_vendor_registration_link, true) do
      post send_vendor_registration_link_quotation_proposal_url(@quotation)
    end
    assert_match "Registration link sent", flash[:notice]
  end

  private

  def full_registration_params(mobile)
    words = "We supply quality certified seeds and farm inputs to farmers and organisations across the district with timely delivery and support."
    cheque = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4 cheque"), "application/pdf", original_filename: "cheque.pdf")
    {
      stakeholder_category_id: @stakeholder.id, firm_name: "Ramu Traders Firm", vendor_name: "Ramu Traders", firm_type: "Company",
      gst_no: "23AAHCS1234F1Z5", pan_no: "AAHCS1234F", email: "ramu@example.com", mobile_no: mobile, address: "Main road",
      state_id: @state.id, district_id: @district.id, block_id: @block.id, pin_no: "462001", contact_person_name: "Ramu",
      contact_person_designation: "Owner", msme: "false", company_status: "Active", firm_profile: words, business_description: words,
      theme_ids: [@theme.id], product_ids: [@product.id],
      vendor_bank_masters_attributes: { "0" => { bank_name: "State Bank", account_type: "Current", account_number: "1234567890",
                                                 ifsc_code: "SBIN0001234", bank_address: "Bhopal", cancelled_cheque: cheque } }
    }
  end
end
