require "test_helper"

# Every employee can be a maker, so the maker menus are open to every
# employee even without RBAC rows; edit and delete stay admin-only.
class EveryEmployeeMakerMenusTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder_category = StakeholderCategory.create!(name: "Menu Stakeholder")
    @employee = EmployeeMaster.create!(designation: "Field Officer", employee_code: "MENU-EMP", email_id: "menu.emp@example.com",
                                       name: "Menu Employee", stakeholder_category: @stakeholder_category, user_type: "User")
    sign_in User.find_by!(email: @employee.email_id)
  end

  test "an employee without RBAC rows sees the maker menus" do
    get root_url
    assert_response :success

    ["LG", "Vendor Selection Criteria", "Product Entry", "Product Type Entry", "Vendor Registration Form",
     "Quotation Proposal", "Banks", "Assets", "Asset Insurance", "User Manual", "Change Password"].each do |label|
      assert_select "#app-sidebar", text: /#{Regexp.escape(label)}/, message: "#{label} missing"
    end
    assert_select "#app-sidebar a[href='#{quotation_proposals_path}']"
    assert_select "#app-sidebar a[href='#{list_vendor_registrations_path}']"
    # Admin masters stay hidden.
    assert_select "#app-sidebar a[href='#{employee_masters_path}']", count: 0
    assert_select "#app-sidebar a[href='#{approval_channels_path}']", count: 0
  end

  test "an employee without RBAC rows can open the maker pages but not admin pages" do
    [states_path, products_path, product_varieties_path, vendor_bank_masters_path, assets_path,
     asset_insurances_path, quotation_proposals_path, list_quotation_proposals_path,
     vendor_registrations_path, list_vendor_registrations_path,
     url_for(controller: "vendor_selection_criteria", action: :new, only_path: true)].each do |path|
      get path
      assert_response :success, "#{path} -> #{response.status} #{flash[:alert]}"
    end

    get employee_masters_path
    assert_redirected_to root_path
  end

  test "an employee opens their own quotation but not someone else's" do
    theme = Theme.create!(name: "Menu Theme", stakeholder_category: @stakeholder_category)
    other = EmployeeMaster.create!(designation: "Field Officer", employee_code: "MENU-OTHER", email_id: "menu.other@example.com",
                                   name: "Menu Other", stakeholder_category: @stakeholder_category, user_type: "User")
    own = menu_quotation(theme, User.find_by!(email: @employee.email_id))
    others = menu_quotation(theme, User.find_by!(email: other.email_id))

    get quotation_proposal_url(own)
    assert_response :success

    get quotation_proposal_url(others)
    assert_redirected_to root_path
  end

  test "a login without an employee record gets nothing extra" do
    sign_out :user
    user = User.create!(email: "no.employee@example.com", password: "Pass@1234", password_confirmation: "Pass@1234")
    sign_in user
    get products_path
    assert_redirected_to root_path
  end

  private

  def menu_quotation(theme, user)
    quotation = QuotationProposal.new(procurement_amount_bucket: "below_10k", proposal_end_date: Date.current + 7.days,
                                      remark: "Remark", subject: "Menu test quotation subject", theme: theme, user: user)
    quotation.quotation_proposal_items.build(item_name: "Pen", quantity: 1, max_rate: 10, remark: "Item", unit: Unit.create!(name: "Menu Unit #{user.id}"))
    quotation.save!(validate: false)
    quotation
  end
end
