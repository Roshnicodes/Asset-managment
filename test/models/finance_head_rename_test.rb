require "test_helper"

# Renaming the Finance head's designation (Senior Manager Finance -> PD Finance)
# must not change who approves vendor registrations, sits third on the
# committee or runs the Finance queue, nor touch approvals already running.
class FinanceHeadRenameTest < ActiveSupport::TestCase
  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "Rename Stakeholder")
    @finance = EmployeeMaster.create!(name: "Prabhjot Test", employee_code: "FH-1", email_id: "fh1@example.com",
                                      designation: "Senior Manager Finance", stakeholder_category: @stakeholder, user_type: "User")
    @maker = EmployeeMaster.create!(name: "Maker Test", employee_code: "FH-2", email_id: "fh2@example.com",
                                    designation: "Procurement Maker", stakeholder_category: @stakeholder, user_type: "User")
    theme = Theme.create!(name: "Rename Theme", stakeholder_category: @stakeholder)
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: @stakeholder, theme: theme)
    channel.approval_channel_steps.build(current_action: "Proposal Create", previous_action: "NA", step_number: 1, to_responsible_user: @maker)
    channel.save!
    @vendor = VendorRegistration.new(vendor_name: "Rename Vendor", mobile_no: "9876503333", stakeholder_category: @stakeholder)
    @vendor.save!(validate: false)
    VendorRegistrationTheme.create!(vendor_registration: @vendor, theme: theme)
  end

  test "after renaming to PD Finance the same person approves, sits third and runs the queue" do
    running = ApprovalRequestBuilder.create_for!(@vendor, form_name: "Vendor Registration")
    @finance.update_columns(designation: "PD Finance")

    assert_equal [@finance], running.reload.approval_steps.map(&:employee_master), "a running approval stays with the same person"
    assert_equal @finance, ApprovalRequestBuilder.direct_vendor_registration_approver!
    assert_equal @finance, QuotationProposal.programme_director_finance_member
    assert @finance.reload.finance_head?
    running.approve!(employee: @finance, remark: "OK")
    assert_equal "approved", running.reload.status
  end

  test "only the finance head names count" do
    %w[Senior\ Manager\ Finance PD\ Finance PD\ -\ Finance Programme\ Director\ -\ Finance].each do |name|
      assert EmployeeMaster.finance_head_designation?(name), name
    end
    %w[Assistant\ Manager\ Finance Finance\ Officer Director].each do |name|
      assert_not EmployeeMaster.finance_head_designation?(name), name
    end
  end
end
