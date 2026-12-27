# frozen_string_literal: true

class Conservatorship < ApplicationRecord
  STATUSES = %w[pending active final_accounting_pending closed deceased].freeze
  FIDUCIARY_TYPES = %w[
    conservator_of_estate
    guardian_of_person
    plenary_conservator
    public_guardian
  ].freeze

  belongs_to :firm
  belongs_to :ward
  belongs_to :lead_attorney, class_name: "Attorney", optional: true

  has_many :surety_bonds, dependent: :destroy
  has_many :ward_assets, dependent: :destroy
  has_many :ledger_entries, dependent: :destroy
  has_many :court_deadlines, dependent: :destroy
  has_many :accounting_packets, dependent: :destroy

  validates :case_number, presence: true, uniqueness: { scope: :firm_id }
  validates :court_name, :state_code, :county_code, :appointed_on, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :fiduciary_type, inclusion: { in: FIDUCIARY_TYPES }

  scope :active_billable, -> { where(status: %w[active final_accounting_pending]) }
  scope :in_state, ->(state) { where(state_code: state.to_s.upcase) }
  scope :needing_annual_accounting, ->(as_of = Date.current) {
    active_billable.where("accounting_period_end <= ?", as_of + 30.days)
  }

  def active_bond_coverage_cents
    surety_bonds.where(status: "active")
                .where("expires_on >= ?", Date.current)
                .sum(:penal_sum_cents)
  end

  def total_liquid_assets_cents
    ward_assets.where(asset_type: %w[checking savings brokerage money_market cd])
               .sum(:current_value_cents)
  end

  # Restricted accounts under court-blocked order do not require surety bond coverage
  # in most probate jurisdictions.
  def unrestricted_assets_cents
    ward_assets.where(asset_type: %w[checking savings brokerage money_market cd])
               .where(is_restricted: false)
               .sum(:current_value_cents)
  end

  def check_bond_adequacy!
    BondSentinel::CoverageChecker.new(self).evaluate
  end

  def billable_for_month?(month_date)
    return false unless %w[active final_accounting_pending].include?(status)
    appointed_on <= month_date.end_of_month
  end

  def template_pack_key
    if %w[FL TX].include?(state_code) && !ActiveModel::Type::Boolean.new.cast(ENV["ENABLE_FL_TX_TEMPLATES"])
      # TODO: remove guard once Florida and Texas annual guardianship plan ODTs pass QA
      return "generic_annual_accounting_v1"
    end

    "#{state_code.downcase}_#{county_code.downcase}_annual_v1"
  end

  def schedule_fiduciary_deadlines!
    transaction do
      unless court_deadlines.exists?(deadline_type: "initial_inventory")
        court_deadlines.create!(
          deadline_type: "initial_inventory",
          due_on: appointed_on + 90.days,
          notes: "Auto-scheduled by fiduciary_calendar"
        )
      end

      next_accounting_due = accounting_period_end + 60.days
      unless court_deadlines.exists?(deadline_type: "annual_accounting", due_on: next_accounting_due)
        deadline = court_deadlines.create!(
          deadline_type: "annual_accounting",
          due_on: next_accounting_due,
          notes: "Annual court accounting and heir notice"
        )
        # TODO: wire HeirNoticeQueueJob.perform_at(deadline.due_on - 21.days, deadline.id)
        Rails.logger.info("[fiduciary_calendar] queued heir_notice_queue stub for deadline=#{deadline.id}")
      end
    end
  end

  def restricted_account_guard_active?
    restricted_account_required && ward_assets.where(is_restricted: true).exists?
  end
end
