require "test_helper"

# ASA (no setting): every vendor registration goes to the Senior Manager
# Finance. PAPL (VENDORS_BY_STAKEHOLDER=true): to the Senior Manager Finance
# of the vendor's own stakeholder, else through its approval channel as before.
class VendorApproverByStakeholderTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @asa = StakeholderCategory.create!(name: "ASA")
    @papl = StakeholderCategory.create!(name: "PAPL")
    state = State.create!(name: "Appr State", code: "AS")
    district = District.create!(name: "Appr District", state: state)
    @block = Block.create!(name: "Appr Block", district: district)
    @asa_finance = employee("ASA Finance", "AP-FIN", @asa, "Senior Manager Finance")
    @papl_head = employee("PAPL Head", "AP-HEAD", @papl, "Business Head")
    theme = Theme.create!(name: "Appr Theme", stakeholder_category: @papl)
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: @papl, theme: theme)
    channel.approval_channel_steps.build(current_action: "Head Approval", previous_action: "NA", step_number: 1, to_responsible_user: @papl_head)
    channel.save!
    @papl_vendor = VendorRegistration.new(vendor_name: "Papl Vendor", mobile_no: "9876501111", stakeholder_category: @papl,
                                          state: state, district: district, block: @block, submitted_at: Time.current, submitted_ip: "1")
    @papl_vendor.save!(validate: false)
    VendorRegistrationTheme.create!(vendor_registration: @papl_vendor, theme: theme)
  end

  teardown { ENV.delete("VENDORS_BY_STAKEHOLDER") }

  test "ASA (no setting): the Senior Manager Finance approves, as now" do
    request = ApprovalRequestBuilder.create_for!(@papl_vendor, form_name: "Vendor Registration")
    assert_equal [@asa_finance], request.approval_steps.map(&:employee_master)
  end

  test "PAPL without its own Senior Manager Finance: the approval channel, as before" do
    ENV["VENDORS_BY_STAKEHOLDER"] = "true"
    request = ApprovalRequestBuilder.create_for!(@papl_vendor, form_name: "Vendor Registration")
    assert_includes request.approval_steps.map(&:employee_master), @papl_head
    assert_not_includes request.approval_steps.map(&:employee_master), @asa_finance

    request.destroy!
    invitation_request = ApprovalRequestBuilder.create_direct_finance_for_vendor_invitation!(@papl_vendor.reload)
    assert_not_includes invitation_request.approval_steps.map(&:employee_master), @asa_finance
  end

  test "PAPL with its own Senior Manager Finance: that person approves" do
    ENV["VENDORS_BY_STAKEHOLDER"] = "true"
    papl_finance = employee("PAPL Finance", "AP-PFIN", @papl, "Senior Manager Finance")
    request = ApprovalRequestBuilder.create_for!(@papl_vendor, form_name: "Vendor Registration")
    assert_equal [papl_finance], request.approval_steps.map(&:employee_master)
  end

  private

  def employee(name, code, stakeholder, designation)
    EmployeeMaster.create!(name: name, employee_code: code, email_id: "#{code.downcase}@example.com", designation: designation,
                           stakeholder_category: stakeholder, user_type: "User")
  end
end
