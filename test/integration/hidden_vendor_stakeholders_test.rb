require "test_helper"

# PAPL hides the vendors of ASA (HIDDEN_VENDOR_STAKEHOLDERS=ASA); with the
# setting empty, every vendor is shown as before.
class HiddenVendorStakeholdersTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  self.fixture_table_names = []

  setup do
    @asa = StakeholderCategory.create!(name: "ASA")
    @papl = StakeholderCategory.create!(name: "PAPL")
    state = State.create!(name: "Hide State", code: "HS")
    district = District.create!(name: "Hide District", state: state)
    @block = Block.create!(name: "Hide Block", district: district)
    @admin = EmployeeMaster.create!(designation: "Admin", employee_code: "HIDE-ADM", email_id: "hide.admin@example.com",
                                    name: "Hide Admin", stakeholder_category: @papl, user_type: "Admin")
    @asa_vendor = vendor("ASA Seeds Vendor", @asa)
    @papl_vendor = vendor("PAPL Agro Vendor", @papl)
  end

  teardown { ENV.delete("HIDDEN_VENDOR_STAKEHOLDERS") }

  test "with ASA hidden, the lists and the vendor page leave ASA vendors out" do
    ENV["HIDDEN_VENDOR_STAKEHOLDERS"] = "ASA"
    assert_equal [@papl_vendor], VendorRegistration.visible_in_app.where(id: [@asa_vendor.id, @papl_vendor.id]).to_a

    sign_in User.find_by!(email: @admin.email_id)
    get list_vendor_registrations_url
    assert_response :success
    assert_match "PAPL Agro Vendor", response.body
    assert_no_match "ASA Seeds Vendor", response.body

    get vendor_registrations_url
    assert_no_match "ASA Seeds Vendor", response.body

    get vendor_registration_url(@asa_vendor)
    assert_redirected_to list_vendor_registrations_path
  end

  test "with nothing hidden every vendor shows as before" do
    assert_equal [@asa_vendor, @papl_vendor].sort_by(&:id), VendorRegistration.visible_in_app.where(id: [@asa_vendor.id, @papl_vendor.id]).order(:id).to_a
    assert_not @asa_vendor.hidden_in_app?
  end

  private

  def vendor(name, stakeholder)
    record = VendorRegistration.new(vendor_name: name, firm_name: name, mobile_no: "98765#{rand(10_000..99_999)}", stakeholder_category: stakeholder,
                                    state: @block.district.state, district: @block.district, block: @block,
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
