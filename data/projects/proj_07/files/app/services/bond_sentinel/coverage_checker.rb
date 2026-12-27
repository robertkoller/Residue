# frozen_string_literal: true

module BondSentinel
  class CoverageChecker
    DEFAULT_MULTIPLIER = 1.0
    STATE_MULTIPLIERS = {
      "CA" => 1.0,
      "IL" => 1.5,
      "AZ" => 1.0,
      "FL" => 1.0
    }.freeze

    EXPIRY_WARNING_DAYS = 45

    Result = Struct.new(
      :adequate?,
      :required_bond_cents,
      :current_bond_cents,
      :shortfall_cents,
      :excluded_restricted_cents,
      :expiring_soon,
      :warnings,
      keyword_init: true
    )

    def initialize(conservatorship)
      @conservatorship = conservatorship
    end

    def evaluate
      if @conservatorship.bond_waived?
        return Result.new(
          adequate?: true,
          required_bond_cents: 0,
          current_bond_cents: @conservatorship.active_bond_coverage_cents,
          shortfall_cents: 0,
          excluded_restricted_cents: 0,
          expiring_soon: false,
          warnings: []
        )
      end

      excluded_cents = restricted_account_guard_exclusions
      unrestricted_cents = @conservatorship.unrestricted_assets_cents
      annual_income_cents = estimated_annual_income_cents

      multiplier = STATE_MULTIPLIERS.fetch(@conservatorship.state_code, DEFAULT_MULTIPLIER)
      required_cents = ((unrestricted_cents + annual_income_cents) * multiplier).round
      current_cents = @conservatorship.active_bond_coverage_cents
      shortfall = [required_cents - current_cents, 0].max

      expiring = expiring_bonds_within_window
      warnings = build_warnings(shortfall, expiring, excluded_cents)
      ensure_bond_motion_deadline!(shortfall) if shortfall.positive?

      Result.new(
        adequate?: shortfall.zero?,
        required_bond_cents: required_cents,
        current_bond_cents: current_cents,
        shortfall_cents: shortfall,
        excluded_restricted_cents: excluded_cents,
        expiring_soon: expiring.any?,
        warnings: warnings
      )
    end

    private

    # RestrictedAccountGuard: only exclude assets backed by a recorded blocked-account court order
    def restricted_account_guard_exclusions
      @conservatorship.ward_assets
                      .where(is_restricted: true)
                      .where.not(restricted_order_ref: [nil, ""])
                      .sum(:current_value_cents)
    end

    def estimated_annual_income_cents
      @conservatorship.ledger_entries
                      .where(entry_type: "receipt")
                      .where("posted_on >= ?", 12.months.ago.to_date)
                      .sum(:amount_cents)
    end

    def expiring_bonds_within_window
      @conservatorship.surety_bonds
                      .where(status: "active")
                      .where(expires_on: Date.current..(Date.current + EXPIRY_WARNING_DAYS.days))
                      .to_a
    end

    def build_warnings(shortfall, expiring, excluded_cents)
      list = []
      list << "Bond shortfall of $#{'%.2f' % (shortfall / 100.0)} detected" if shortfall.positive?
      expiring.each do |bond|
        list << "Surety bond #{bond.bond_number} expires on #{bond.expires_on}"
      end
      if @conservatorship.restricted_account_required? && excluded_cents.zero?
        list << "Restricted account required by court order, but no verified order reference is on file"
      end
      list
    end

    def ensure_bond_motion_deadline!(shortfall)
      return if @conservatorship.court_deadlines.exists?(deadline_type: "bond_increase_motion", status: "pending")

      @conservatorship.court_deadlines.create!(
        deadline_type: "bond_increase_motion",
        due_on: Date.current + 14.days,
        notes: "bond_sentinel flagged shortfall of #{shortfall} cents"
      )
    end
  end
end
