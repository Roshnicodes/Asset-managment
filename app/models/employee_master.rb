class EmployeeMaster < ApplicationRecord
  require Rails.root.join("app/services/employee_login_provisioner")

  attr_accessor :password, :password_confirmation

  # The Finance head who approves vendor registrations, sits third on the
  # quotation committee and runs the Finance queue. The designation has had
  # several names (a promotion renamed it), so any of these counts; letters
  # only, so "PD - Finance" and "PD Finance" match too.
  FINANCE_HEAD_DESIGNATIONS = %w[
    seniormanagerfinance pdfinance programmedirectorfinance programdirectorfinance
  ].freeze

  def self.finance_head_designation?(designation)
    FINANCE_HEAD_DESIGNATIONS.include?(designation.to_s.downcase.gsub(/[^a-z]/, ""))
  end

  # Finance heads in Employee Master, oldest first.
  def self.finance_heads
    where("REGEXP_REPLACE(LOWER(COALESCE(designation, '')), '[^a-z]', '', 'g') IN (?)", FINANCE_HEAD_DESIGNATIONS).order(:id)
  end

  def finance_head?
    self.class.finance_head_designation?(designation)
  end

  belongs_to :stakeholder_category
  belongs_to :state, optional: true
  belongs_to :district, optional: true
  belongs_to :block, optional: true
  has_many :approval_steps, dependent: :restrict_with_error
  has_many :approval_steps_as_from_user,
           class_name: "ApprovalStep",
           foreign_key: :from_user_id,
           dependent: :restrict_with_error,
           inverse_of: :from_user
  has_many :approval_channel_steps_as_from_user,
           class_name: "ApprovalChannelStep",
           foreign_key: :from_user_id,
           dependent: :restrict_with_error,
           inverse_of: :from_user
  has_many :approval_channel_steps_as_responsible_user,
           class_name: "ApprovalChannelStep",
           foreign_key: :to_responsible_user_id,
           dependent: :restrict_with_error,
           inverse_of: :to_responsible_user

  USER_TYPES = ["User", "Admin"].freeze

  before_validation :normalize_login_fields

  validates :name, :email_id, :user_type, :employee_code, presence: true
  validates :employee_code, uniqueness: { case_sensitive: false }
  validates :email_id, uniqueness: true
  validates :user_type, inclusion: { in: USER_TYPES }
  validate :passwords_must_match
  validate :district_belongs_to_state
  validate :block_belongs_to_district

  after_commit :provision_login_access, on: %i[create update]

  def login_ready?
    employee_code.present? && User.exists?(email: email_id.to_s.strip.downcase)
  end

  private

  def normalize_login_fields
    self.employee_code = employee_code.to_s.strip.upcase.presence
    self.email_id = email_id.to_s.strip.downcase.presence
  end

  def provision_login_access
    ::EmployeeLoginProvisioner.provision_for!(self, password: password, password_confirmation: password_confirmation)
  end

  def passwords_must_match
    return if password.blank? && password_confirmation.blank?
    return if password == password_confirmation

    errors.add(:password_confirmation, "does not match password")
  end

  def district_belongs_to_state
    return if district.blank? || state.blank? || district.state_id == state_id

    errors.add(:district_id, "must belong to the selected state")
  end

  def block_belongs_to_district
    return if block.blank? || district.blank? || block.district_id == district_id

    errors.add(:block_id, "must belong to the selected district")
  end
end
