require "test_helper"

# PAPL server: HIDDEN_VENDOR_STAKEHOLDERS=ASA and VENDORS_BY_STAKEHOLDER=true.
# ASA server: neither is set, so every approved vendor shows as before.
class VendorStakeholderVisibilityTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @asa = StakeholderCategory.create!(name: "ASA")
    @papl = StakeholderCategory.create!(name: "PAPL")
    @pgpl = StakeholderCategory.create!(name: "PGPL")
    state = State.create!(name: "Vis State", code: "VS")
    district = District.create!(name: "Vis District", state: state)
    @block = Block.create!(name: "Vis Block", district: district)
    @admin = employee("Vis Admin", "VIS-ADM", @papl, "Admin")
    @papl_maker = employee("Papl Maker", "VIS-PAPL", @papl, "User")
    @pgpl_maker = employee("Pgpl Maker", "VIS-PGPL", @pgpl, "User")
    [@papl, @pgpl].each do |stakeholder|
      %w[vendor_registration vendor_registration_list vendor_registration_main].each do |menu|
        MenuPermission.create!(stakeholder_category: stakeholder, designation: "Maker", menu_identifier: menu, can_view: true)
      end
    end
    @asa_vendor = vendor("ASA Seeds Vendor", @asa)
    @papl_vendor = vendor("PAPL Agro Vendor", @papl)
    @pgpl_vendor = vendor("PGPL Green Vendor", @pgpl)
  end

  teardown do
    ENV.delete("HIDDEN_VENDOR_STAKEHOLDERS")
    ENV.delete("VENDORS_BY_STAKEHOLDER")
  end

  test "ASA server (no settings): every approved vendor shows as before" do
    sign_in user_for(@papl_maker)
    get list_vendor_registrations_url
    assert_response :success
    %w[ASA\ Seeds\ Vendor PAPL\ Agro\ Vendor PGPL\ Green\ Vendor].each { |name| assert_match name, response.body }
    get vendor_registration_url(@asa_vendor)
    assert_response :success
  end

  test "PAPL server: each login sees its own stakeholder's vendors, ASA never" do
    ENV["HIDDEN_VENDOR_STAKEHOLDERS"] = "ASA"
    ENV["VENDORS_BY_STAKEHOLDER"] = "true"

    sign_in user_for(@papl_maker)
    get list_vendor_registrations_url
    assert_match "PAPL Agro Vendor", response.body
    assert_no_match "PGPL Green Vendor", response.body
    assert_no_match "ASA Seeds Vendor", response.body
    sign_out :user

    sign_in user_for(@pgpl_maker)
    get list_vendor_registrations_url
    assert_match "PGPL Green Vendor", response.body
    assert_no_match "PAPL Agro Vendor", response.body
    assert_no_match "ASA Seeds Vendor", response.body
    sign_out :user

    sign_in user_for(@admin)
    get list_vendor_registrations_url
    assert_match "PAPL Agro Vendor", response.body
    assert_match "PGPL Green Vendor", response.body
    assert_no_match "ASA Seeds Vendor", response.body
    get vendor_registration_url(@asa_vendor)
    assert_redirected_to list_vendor_registrations_path
  end

  test "My Approvals leaves out ASA's approvals only when ASA is hidden" do
    asa_pending = pending_request(@asa_vendor)
    papl_pending = pending_request(@papl_vendor)
    sign_in user_for(@admin)

    get approval_requests_url(status: "pending")
    assert_equal [asa_pending, papl_pending].map(&:id).sort, controller.instance_variable_get(:@pending_approval_requests).map(&:id).sort

    ENV["HIDDEN_VENDOR_STAKEHOLDERS"] = "ASA"
    get approval_requests_url(status: "pending")
    assert_equal [papl_pending.id], controller.instance_variable_get(:@pending_approval_requests).map(&:id)
    assert_equal [papl_pending.id], ApprovalRequest.visible_in_app.where(id: [asa_pending.id, papl_pending.id]).pluck(:id)
  end

  test "employees, stakeholders and quotations of ASA are hidden only when ASA is hidden" do
    asa_employee = employee("Asa Person", "VIS-ASA", @asa, "User")
    asa_theme = Theme.create!(name: "Asa Quote Theme", stakeholder_category: @asa)
    papl_theme = Theme.create!(name: "Papl Quote Theme", stakeholder_category: @papl)
    asa_quote = quote("ASA only quotation subject for test", asa_theme)
    papl_quote = quote("PAPL quotation subject for the test", papl_theme)
    sign_in user_for(@admin)

    get employee_masters_url(per_page: 500)
    assert_match "Asa Person", response.body
    get quotation_proposals_url
    assert_match asa_quote.subject, response.body

    ENV["HIDDEN_VENDOR_STAKEHOLDERS"] = "ASA"
    get employee_masters_url(per_page: 500)
    assert_no_match "Asa Person", response.body
    assert_match "Papl Maker", response.body
    get stakeholder_categories_url
    assert_no_match(/>\s*ASA\s*</, response.body)
    assert_match "PAPL", response.body
    get quotation_proposals_url
    assert_no_match asa_quote.subject, response.body
    assert_match papl_quote.subject, response.body
    assert_equal [papl_quote.id], QuotationProposal.visible_in_app.where(id: [asa_quote.id, papl_quote.id]).pluck(:id)
    assert_not_includes EmployeeMaster.visible_in_app, asa_employee
  end

  private

  def quote(subject, theme)
    record = QuotationProposal.new(subject: subject, theme: theme, user: user_for(@admin), proposal_end_date: Date.current + 3,
                                   remark: "r", procurement_amount_bucket: "below_10k")
    record.save!(validate: false)
    record
  end

  def pending_request(vendor)
    request = vendor.approval_request
    request.update!(status: "pending")
    request.approval_steps.create!(employee_master: @admin, level: 1, status: "pending", current_action: "Approve", previous_action: "NA")
    request
  end

  def employee(name, code, stakeholder, type)
    EmployeeMaster.create!(name: name, employee_code: code, email_id: "#{code.downcase}@example.com", designation: "Maker",
                           stakeholder_category: stakeholder, user_type: type)
  end

  def user_for(employee)
    User.find_by!(email: employee.email_id)
  end

  def vendor(name, stakeholder)
    record = VendorRegistration.new(vendor_name: name, firm_name: name, mobile_no: "9#{rand(100_000_000..999_999_999)}", stakeholder_category: stakeholder,
                                    state: @block.district.state, district: @block.district, block: @block, user: user_for(@admin),
                                    submitted_at: Time.current, submitted_ip: "127.0.0.1", address: "Addr", pan_no: "ABCDE1234F")
    record.save!(validate: false)
    theme = Theme.create!(name: "#{name} Theme", stakeholder_category: stakeholder)
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: stakeholder, theme: theme)
    channel.approval_channel_steps.build(current_action: "Approve", previous_action: "NA", step_number: 1, to_responsible_user: @admin)
    channel.save!
    ApprovalRequest.create!(approval_channel: channel, approvable: record, form_name: "Vendor Registration", status: "approved", current_level: 1)
    record
  end
end
