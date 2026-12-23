require "test_helper"

# The Vendor Registration page has three tabs: the blank registration form,
# a registration link to any mobile, and the unregistered vendors of the
# maker's quotations (fill the form or send / copy the link).
class RegisterFromQuotationVendorTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "FromQ Stakeholder")
    @theme = Theme.create!(name: "FromQ Theme", stakeholder_category: @stakeholder)
    @product = Product.create!(name: "FromQ Seed", theme: @theme)
    @state = State.create!(name: "FromQ State", code: "FQ")
    @district = District.create!(name: "FromQ District", state: @state)
    @block = Block.create!(name: "FromQ Block", district: @district)
    @unit = Unit.create!(name: "FromQ Unit")
    @maker = employee("FromQ Maker", "FQ-MK", "Procurement Maker", "User")
    @other = employee("FromQ Other", "FQ-OT", "Procurement Maker", "User")
    @admin = employee("FromQ Admin", "FQ-AD", "Admin", "Admin")
    @finance = employee("FromQ Finance", "FQ-FIN", "Senior Manager Finance", "User")
    %w[vendor_registration vendor_registration_main].each do |menu|
      MenuPermission.create!(stakeholder_category: @stakeholder, designation: "Procurement Maker", menu_identifier: menu, can_view: true)
    end
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: @stakeholder, theme: @theme)
    channel.approval_channel_steps.build(current_action: "Approval", previous_action: "NA", step_number: 1, to_responsible_user: @finance)
    channel.save!

    @mine = quotation_with_unregistered(user_for(@maker), "Ramu Traders", "9876505555")
    @theirs = quotation_with_unregistered(user_for(@other), "Shyam Traders", "9876506666")
  end

  test "a maker sees the three tabs and only the unregistered vendors of their quotations" do
    sign_in user_for(@maker)
    get vendor_registrations_url
    assert_response :success
    assert_select ".vr-tabs a.vr-tab[href='#{new_vendor_registration_path}']", text: /Registration Form/
    assert_select ".vr-tabs a.vr-tab[href='#{new_vendor_registration_invitation_path}']", text: /Send Registration Link/
    assert_select ".vr-tabs a.vr-tab[href='#{vendor_registrations_path(tab: "unregistered")}']", text: /Unregistered Vendors\s*1/
    assert_select ".vr-pending__item", count: 0, message: "list opens from the tab"

    get vendor_registrations_url(tab: "unregistered")
    assert_select ".vr-tab.is-active", text: /Unregistered Vendors/
    assert_select ".vr-pending__item", count: 1
    assert_select ".vr-pending__item", text: /Ramu Traders.*9876505555.*QTN-#{@mine[:quotation].id}/m
    assert_select ".vr-pending__item a[href='#{new_vendor_registration_path(provisional_id: @mine[:vendor].id)}']", text: /Register/
    assert_select ".vr-pending__item form[action='#{registration_link_vendor_registrations_path}'] input[name=provisional_id][value='#{@mine[:vendor].id}']"

    # The blank form and the free link are open to makers again.
    get new_vendor_registration_url
    assert_response :success
    get new_vendor_registration_invitation_url
    assert_response :success
    # Another maker's unregistered vendor does not prefill the form.
    get new_vendor_registration_url(provisional_id: @theirs[:vendor].id)
    assert_response :success
    assert_select "input[name=provisional_id]", count: 0
  end

  test "a maker registers a vendor from the blank form" do
    sign_in user_for(@maker)
    assert_difference -> { VendorRegistration.count }, 1 do
      post vendor_registrations_url, params: { vendor_registration: full_params("9876507777") }
    end
    vendor = VendorRegistration.order(:id).last
    assert_equal "9876507777", vendor.mobile_no
    assert_not vendor.provisional?
  end

  test "filling the form completes the same vendor; the quotation keeps it" do
    sign_in user_for(@maker)
    get new_vendor_registration_url(provisional_id: @mine[:vendor].id)
    assert_response :success
    assert_select "input[name=provisional_id][value='#{@mine[:vendor].id}']"
    assert_select "input[name='vendor_registration[mobile_no]'][readonly][value='9876505555']"
    assert_select "input[name='vendor_registration[vendor_name]'][value='Ramu Traders']"

    assert_no_difference -> { VendorRegistration.count } do
      post vendor_registrations_url, params: { provisional_id: @mine[:vendor].id, vendor_registration: full_params("9876505555") }
    end
    vendor = @mine[:vendor].reload
    assert_not vendor.provisional?
    assert_equal [@finance], vendor.approval_request.approval_steps.map(&:employee_master)
    assert_equal vendor.id, @mine[:quotation].reload.selected_vendor_registration_id
    assert_not @mine[:quotation].selected_vendor_needs_registration_link?

    get vendor_registrations_url(tab: "unregistered")
    assert_select ".vr-pending__item", count: 0
  end

  test "send / copy registration link opens the link page" do
    sign_in user_for(@maker)
    QuotationVendorSmsGateway.stub(:send_vendor_registration_link, true) do
      assert_difference -> { VendorRegistrationInvitation.count }, 1 do
        post registration_link_vendor_registrations_url, params: { provisional_id: @mine[:vendor].id }
      end
    end
    invitation = VendorRegistrationInvitation.order(:id).last
    assert_equal @mine[:vendor], invitation.vendor_registration
    assert_redirected_to vendor_registration_invitation_path(invitation)
    follow_redirect!
    assert_select "button", text: "Copy Link"
  end

  test "an admin keeps the blank form and the free link" do
    sign_in user_for(@admin)
    get new_vendor_registration_url
    assert_response :success
    get new_vendor_registration_invitation_url
    assert_response :success
    get vendor_registrations_url(tab: "unregistered")
    assert_select ".vr-pending__item", count: 2
  end

  private

  def employee(name, code, designation, type)
    EmployeeMaster.create!(name: name, employee_code: code, email_id: "#{code.downcase}@example.com", designation: designation,
                           stakeholder_category: @stakeholder, user_type: type)
  end

  def user_for(employee)
    User.find_by!(email: employee.email_id)
  end

  def quotation_with_unregistered(user, name, mobile)
    vendor = VendorRegistration.create_provisional!(vendor_name: name, firm_name: "", mobile_no: mobile, user: user, theme: @theme)
    quotation = QuotationProposal.new(procurement_amount_bucket: "above_10k", proposal_end_date: Date.current + 7, remark: "r",
                                      subject: "From quotation subject for the test", theme: @theme, user: user,
                                      workflow_status: "vendor_selected", vendor_rule_enforced: true)
    quotation.save!(validate: false)
    item = quotation.quotation_proposal_items.create!(item_name: "Seed", unit: @unit, quantity: 2, max_rate: 1000, remark: "Item")
    row = quotation.quotation_proposal_vendors.create!(vendor_registration: vendor, response_status: "responded")
    row.vendor_items.find_or_create_by!(quotation_proposal_item: item).update!(quoted_rate: 900, gst_percentage: 5)
    quotation.update_columns(selected_vendor_registration_id: vendor.id)
    { vendor: vendor, quotation: quotation }
  end

  def full_params(mobile)
    words = "We supply quality certified seeds and farm inputs to farmers and organisations across the district with timely delivery and support."
    cheque = Rack::Test::UploadedFile.new(StringIO.new("%PDF-1.4 cheque"), "application/pdf", original_filename: "cheque.pdf")
    {
      stakeholder_category_id: @stakeholder.id, firm_name: "Ramu Traders Firm", vendor_name: "Ramu Traders", firm_type: "Company",
      gst_no: "23AAHCS1234F1Z5", pan_no: "AAHCS1234F", email: "ramu.fq@example.com", mobile_no: mobile, address: "Main road",
      state_id: @state.id, district_id: @district.id, block_id: @block.id, pin_no: "462001", contact_person_name: "Ramu",
      contact_person_designation: "Owner", msme: "false", company_status: "Active", firm_profile: words, business_description: words,
      theme_ids: [@theme.id], product_ids: [@product.id],
      vendor_bank_masters_attributes: { "0" => { bank_name: "State Bank", account_type: "Current", account_number: "1234567890",
                                                 ifsc_code: "SBIN0001234", bank_address: "Bhopal", cancelled_cheque: cheque } }
    }
  end
end
