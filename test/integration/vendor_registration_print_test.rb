require "test_helper"

class VendorRegistrationPrintTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @stakeholder = StakeholderCategory.create!(name: "Print Stakeholder")
    state = State.create!(name: "Print State", code: "PS")
    district = District.create!(name: "Print District", state: state)
    block = Block.create!(name: "Print Block", district: district)
    @owner = employee("Print Owner", "PR-OWN", "User")
    @admin = employee("Print Admin", "PR-ADM", "Admin")
    @other = employee("Print Other", "PR-OTH", "User")
    %w[vendor_registration vendor_registration_main].each do |menu|
      MenuPermission.create!(stakeholder_category: @stakeholder, designation: "Maker", menu_identifier: menu, can_view: true)
    end
    @vendor = VendorRegistration.new(vendor_name: "Print Vendor", firm_name: "Print Firm Pvt Ltd", mobile_no: "9876502222",
                                     pan_no: "ABCDE1234F", email: "print.vendor@example.com", address: "Main Road",
                                     stakeholder_category: @stakeholder, state: state, district: district, block: block,
                                     user: User.find_by!(email: @owner.email_id), submitted_at: Time.current, submitted_ip: "1")
    @vendor.save!(validate: false)
    DocumentMaster.create!(name: "Print PAN Copy", mandatory: true, stakeholder_category: @stakeholder)
    DocumentMaster.create!(name: "Print Brochure", mandatory: false, stakeholder_category: @stakeholder)
    @vendor.vendor_bank_masters.create!(bank_name: "State Bank", account_number: "123456789", ifsc_code: "SBIN0001234", bank_address: "Bhopal") rescue nil
  end

  test "the owner and an admin can print the registration form" do
    [@owner, @admin].each do |person|
      sign_in User.find_by!(email: person.email_id)
      get vendor_registration_url(@vendor)
      assert_select "a[href='#{print_vendor_registration_path(@vendor)}']", text: /Print/

      get print_vendor_registration_url(@vendor)
      assert_response :success
      assert_match "VENDOR REGISTRATION FORM", response.body
      assert_match format("VEN-%03d", @vendor.id), response.body
      assert_match "Print Firm Pvt Ltd", response.body
      assert_match "Mandatory documents: 0 of 1 uploaded", response.body
      assert_select "th", text: /PAN No\s*\*/
      assert_select "th", text: /\ARegistration Type\z/
      assert_select "td span.vrp-no", text: "Not filled"
      assert_select "td span.vrp-must", text: "Mandatory"
      assert_select "td span.vrp-opt", text: "Optional"
      %w[Basic\ Information Contact\ and\ Location Business\ Status Theme\ and\ Product\ Selection Bank\ Details Document\ Uploads Approval].each do |title|
        assert_match title, response.body
      end
      sign_out :user
    end
  end

  test "someone who cannot view the vendor cannot print it" do
    sign_in User.find_by!(email: @other.email_id)
    get print_vendor_registration_url(@vendor)
    assert_response :redirect
    assert_no_match "Print Firm Pvt Ltd", response.body
  end

  private

  def employee(name, code, type)
    EmployeeMaster.create!(name: name, employee_code: code, email_id: "#{code.downcase}@example.com", designation: "Maker",
                           stakeholder_category: @stakeholder, user_type: type)
  end
end
