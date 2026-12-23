require "test_helper"

# Any employee login with the Quotation Proposal form menu right may make a
# quotation; being a channel's "Proposal Create" maker is not needed. The
# approval follows the approval channel of the quotation's theme.
class QuotationAnyMakerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "Any Maker Stakeholder")
    @with_menu = employee("Menu Person", "AM-MENU", "Field Officer")
    @without_menu = employee("No Menu Person", "AM-NOMENU", "Accountant")
    MenuPermission.create!(stakeholder_category: @stakeholder, designation: "Field Officer", menu_identifier: "quotation_proposal_form", can_view: true)
  end

  test "an employee with the form menu right makes quotations without being a channel maker" do
    sign_in user_for(@with_menu)
    get new_quotation_proposal_url
    assert_response :success
  end

  # Every employee is a maker now, also without an RBAC row.
  test "an employee without the form menu right can make quotations too" do
    sign_in user_for(@without_menu)
    get new_quotation_proposal_url
    assert_response :success
  end

  test "the quotation's approval channel is chosen by its theme" do
    wrd = Theme.create!(name: "WRD Any", stakeholder_category: @stakeholder)
    agriculture = Theme.create!(name: "Agriculture Any", stakeholder_category: @stakeholder)
    approver = employee("Theme Approver", "AM-APR", "Manager")
    channels = [wrd, agriculture].to_h do |theme|
      channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Quotation Request", stakeholder_category: @stakeholder, theme: theme)
      channel.approval_channel_steps.build(current_action: "L1 Approval", previous_action: "NA", step_number: 1, to_responsible_user: approver)
      channel.save!
      [theme, channel]
    end

    [wrd, agriculture].each do |theme|
      quotation = QuotationProposal.new(theme: theme, user: user_for(@with_menu))
      assert_equal channels[theme], ApprovalRequestBuilder.approval_channel_for(quotation, form_name: "Quotation Request"), theme.name
    end
  end

  private

  def employee(name, code, designation)
    EmployeeMaster.create!(name: name, employee_code: code, email_id: "#{code.downcase}@example.com", designation: designation,
                           stakeholder_category: @stakeholder, user_type: "User")
  end

  def user_for(employee)
    User.find_by!(email: employee.email_id)
  end
end
