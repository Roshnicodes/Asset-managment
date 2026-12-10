require "openssl"

# Opened from ESS (IT Tools → Apurti): ESS sends a short-lived signed link with the employee code, so the employee
# lands here already signed in – their Apurti password is not asked. The employee code is the same in both systems.
#
#   GET /ess/sign_in/<emp_code>?expires_at=<unix>&signature=<hex>
#   signature = HMAC-SHA256(ESS_SSO_SECRET, "<emp_code>:<expires_at>")   (same secret as APURTI_SSO_SECRET in ESS)
#
# Off until ESS_SSO_SECRET is set on this server. Any problem (bad / old link, unknown code) ends on the normal
# login page – nothing about the account is revealed.
class EssSignInsController < ApplicationController
  skip_before_action :authenticate_user!, raise: false
  skip_before_action :authorize_rbac_menu_access!, raise: false

  MAX_AGE = 5.minutes   # links are made valid for 2 minutes; a little slack for clock differences

  def show
    user = valid_link? && user_for(params[:emp_code])
    unless user
      Rails.logger.warn("ESS sign-in refused for employee_code=#{params[:emp_code].to_s.first(30)}")
      return redirect_to new_user_session_path, alert: "This ESS link has expired or is not valid. Please open Apurti again from ESS, or log in here."
    end

    sign_out(current_user) if current_user && current_user != user
    sign_in(user)
    redirect_to after_sign_in_path_for(user)
  end

  private

  def valid_link?
    secret = ENV["ESS_SSO_SECRET"].to_s
    expires_at = params[:expires_at].to_i
    return false if secret.blank? || params[:signature].blank?
    return false if expires_at < Time.current.to_i || expires_at > (Time.current + MAX_AGE).to_i

    expected = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{params[:emp_code]}:#{expires_at}")
    ActiveSupport::SecurityUtils.secure_compare(expected, params[:signature].to_s)
  end

  # same lookup as the normal login with an employee code
  def user_for(code)
    User.find_for_database_authentication(email: code.to_s)
  end
end
