require "test_helper"

# The vendor registration form is one page: every part shows at once, with no
# Next / Previous steps.
class VendorRegistrationSinglePageTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  test "the whole form is on one page without Next / Previous" do
    stakeholder = StakeholderCategory.create!(name: "Single Page Stakeholder")
    maker = EmployeeMaster.create!(name: "Single Maker", employee_code: "SP-MAKER", email_id: "sp.maker@example.com",
                                   designation: "Maker", stakeholder_category: stakeholder, user_type: "Admin")
    MenuPermission.create!(stakeholder_category: stakeholder, designation: "Maker", menu_identifier: "vendor_registration", can_view: true)
    theme = Theme.create!(name: "Single Page Theme", stakeholder_category: stakeholder)
    channel = ApprovalChannel.new(approval_type: "Sequential", form_name: "Vendor Registration", stakeholder_category: stakeholder, theme: theme)
    channel.approval_channel_steps.build(current_action: "Proposal Create", previous_action: "NA", step_number: 1, to_responsible_user: maker)
    channel.save!
    sign_in User.find_by!(email: maker.email_id)

    get new_vendor_registration_url
    assert_response :success
    assert_select "form[data-ui-form-pager]", count: 0
    assert_select "input[name=vendor_registration_form_step]", count: 0
    assert_select ".app-static-pager-nav", count: 0
    titles = css_select(".vendor-single-form .vendor-form-section .app-form-section-title").map { |node| node.text.strip }
    assert_equal ["Basic Information", "Contact and Location", "Business Status", "Theme and Product Selection", "Bank Details", "Document Uploads"], titles
    assert_select ".vendor-single-form > .app-form-actions input[type=submit][value='Submit Registration']"
  end
end
