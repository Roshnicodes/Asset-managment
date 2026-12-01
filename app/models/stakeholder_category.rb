class StakeholderCategory < ApplicationRecord
  # Hidden on this server (HIDDEN_VENDOR_STAKEHOLDERS); all of them when empty.
  scope :visible_in_app, -> { HiddenStakeholder.names.empty? ? all : where.not(id: HiddenStakeholder.ids_scope) }
  belongs_to :office_category, optional: true
  has_many :office_category_masters, dependent: :restrict_with_error
  has_many :office_categories, dependent: :restrict_with_error
  has_many :employee_masters, dependent: :restrict_with_error
  has_one_attached :logo_file

  validates :name, presence: true
end
