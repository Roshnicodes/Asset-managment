class VendorSelectionCriterion < ApplicationRecord
  scope :visible_in_app, lambda {
    next all if HiddenStakeholder.names.empty?

    where.not(theme_id: Theme.where(stakeholder_category_id: HiddenStakeholder.ids_scope).select(:id))
  }
  self.table_name = "vendor_selection_criteria"

  belongs_to :theme
  has_many :quotation_proposal_criteria_selections, dependent: :nullify

  validates :theme, presence: true
  validates :criteria, presence: true
end
