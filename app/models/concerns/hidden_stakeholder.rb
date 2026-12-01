# A stakeholder can be hidden on one server (HIDDEN_VENDOR_STAKEHOLDERS=ASA on
# PAPL): its masters, employees, quotations and approvals are left out of the
# lists there. With the setting empty (ASA) every record shows, as before.
module HiddenStakeholder
  extend ActiveSupport::Concern

  def self.names
    ENV.fetch("HIDDEN_VENDOR_STAKEHOLDERS", "").split(",").map { |name| name.strip.downcase }.reject(&:blank?)
  end

  def self.ids_scope
    StakeholderCategory.where("LOWER(TRIM(name)) IN (?)", names).select(:id)
  end

  included do
    scope :visible_in_app, lambda {
      next all if HiddenStakeholder.names.empty?

      where(stakeholder_category_id: nil).or(where.not(stakeholder_category_id: HiddenStakeholder.ids_scope))
    }
  end
end
