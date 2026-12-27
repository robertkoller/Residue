# frozen_string_literal: true

module WardLedger
  class AccountingRollup
    RECEIPT_CATEGORIES = %w[
      social_security
      pension_annuity
      interest_dividend
      asset_sale_proceeds
      va_benefits
      other_receipt
    ].freeze

    DISBURSEMENT_CATEGORIES = %w[
      facility_care
      caregiver_reimbursement
      personal_allowance
      medical_dental
      legal_fiduciary_fees
      bond_premium
      kinsward_admin_fee
      taxes_insurance
    ].freeze

    # Solo practitioners often book ward haircuts, groceries, or pocket cash as
    # caregiver_reimbursement instead of personal_allowance.
    ALLOWANCE_MISCLASSIFICATION_TERMS = %w[
      haircut salon manicure pocket cash gift_card walmart target groceries snacks
    ].freeze

    Summary = Struct.new(
      :beginning_balance_cents,
      :total_receipts_cents,
      :total_disbursements_cents,
      :ending_balance_cents,
      :schedule_a_by_category,
      :schedule_b_by_category,
      :balanced?,
      :reclassification_candidates,
      :reconciliation_source,
      keyword_init: true
    )

    def initialize(conservatorship, period_start:, period_end:)
      @conservatorship = conservatorship
      @period_start = period_start
      @period_end = period_end
    end

    def call
      entries = scoped_entries.to_a
      beginning_cents = compute_beginning_balance_cents

      receipts = entries.select { |e| e.entry_type == "receipt" }
      disbursements = entries.select { |e| e.entry_type == "disbursement" }

      total_receipts = receipts.sum(&:amount_cents)
      total_disbursements = disbursements.sum(&:amount_cents)
      ending_cents = beginning_cents + total_receipts - total_disbursements

      Summary.new(
        beginning_balance_cents: beginning_cents,
        total_receipts_cents: total_receipts,
        total_disbursements_cents: total_disbursements,
        ending_balance_cents: ending_cents,
        schedule_a_by_category: group_totals(receipts),
        schedule_b_by_category: group_totals(disbursements),
        balanced?: double_entry_balanced?(entries),
        reclassification_candidates: detect_reclassification_candidates(disbursements),
        reconciliation_source: plaid_reconciliation_status
      )
    end

    private

    def scoped_entries
      @conservatorship.ledger_entries
                      .where(posted_on: @period_start..@period_end)
                      .order(:posted_on, :id)
    end

    def compute_beginning_balance_cents
      prior = @conservatorship.ledger_entries.where("posted_on < ?", @period_start)
      prior_receipts = prior.where(entry_type: "receipt").sum(:amount_cents)
      prior_disbursements = prior.where(entry_type: "disbursement").sum(:amount_cents)
      prior_receipts - prior_disbursements
    end

    def group_totals(rows)
      rows.each_with_object(Hash.new(0)) do |entry, memo|
        memo[entry.category] += entry.amount_cents
      end
    end

    def double_entry_balanced?(entries)
      debit_sum = entries.sum { |e| e.debit_account.present? ? e.amount_cents : 0 }
      credit_sum = entries.sum { |e| e.credit_account.present? ? e.amount_cents : 0 }
      debit_sum == credit_sum
    end

    def detect_reclassification_candidates(disbursements)
      disbursements.filter_map do |entry|
        next unless entry.category == "caregiver_reimbursement"

        normalized = entry.memo.to_s.downcase
        matched_term = ALLOWANCE_MISCLASSIFICATION_TERMS.find { |term| normalized.include?(term) }
        next unless matched_term

        {
          ledger_entry_id: entry.id,
          posted_on: entry.posted_on,
          amount_cents: entry.amount_cents,
          suggested_category: "personal_allowance",
          reason: "Memo matches '#{matched_term}'; verify before court filing"
        }
      end
    end

    def plaid_reconciliation_status
      if @conservatorship.firm.plaid_pilot_enabled?
        # TODO: replace with Plaid::TransactionsSync cursor check once read-only bank feed ships
        "plaid_sync_pending_stub"
      else
        "manual_csv_import"
      end
    end
  end
end
