require "test_helper"
require "openssl"

# ESS → Apurti: a signed, short-lived link with the employee code signs the employee in without the Apurti password.
class EssSignInTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []

  setup do
    @old_secret = ENV["ESS_SSO_SECRET"]; ENV["ESS_SSO_SECRET"] = "shared-secret"
    category = StakeholderCategory.create!(name: "ESS Team")
    EmployeeMaster.create!(name: "ESS User", employee_code: "PAPL134", email_id: "ess.user@example.com", user_type: "User", stakeholder_category: category)
    @user = User.find_by!(email: "ess.user@example.com")
  end
  teardown { ENV["ESS_SSO_SECRET"] = @old_secret }

  def link(code, expires_at: 2.minutes.from_now.to_i, secret: "shared-secret")
    sig = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{code}:#{expires_at}")
    ess_sign_in_path(emp_code: code, expires_at: expires_at, signature: sig)
  end

  def signed_in? = request.env["warden"].authenticated?(:user)

  test "a valid ESS link signs the employee in by employee code" do
    get link("PAPL134")
    assert_response :redirect
    assert_not_equal new_user_session_path, URI(response.location).path
    assert signed_in?
    assert_equal @user, request.env["warden"].user(:user)
  end

  test "wrong signature, old link, unknown code or no secret on the server → login page, not signed in" do
    [ link("PAPL134", secret: "other"), link("PAPL134", expires_at: 1.minute.ago.to_i),
      link("PAPL134", expires_at: 1.hour.from_now.to_i), link("NOPE") ].each do |path|
      get path
      assert_redirected_to new_user_session_path
      assert_not signed_in?
    end
    ENV["ESS_SSO_SECRET"] = nil
    get link("PAPL134")
    assert_redirected_to new_user_session_path
  end
end
