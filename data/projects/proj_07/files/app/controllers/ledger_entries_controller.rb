# frozen_string_literal: true

class LedgerEntriesController < ApplicationController
  before_action :set_conservatorship

  def index
    @rollup = WardLedger::AccountingRollup.new(
      @conservatorship,
      period_start: @conservatorship.accounting_period_start,
      period_end: @conservatorship.accounting_period_end
    ).call

    @entries = @conservatorship.ledger_entries.includes(:ward_asset).order(posted_on: :desc, id: :desc)
    @entries = @entries.where(category: params[:category]) if params[:category].present?

    if params[:needs_review] == "true"
      flagged_ids = @rollup.reclassification_candidates.map { |c| c[:ledger_entry_id] }
      @entries = @entries.where(id: flagged_ids)
    end
  end

  def create
    @entry = @conservatorship.ledger_entries.new(ledger_entry_params)
    @entry.created_by_id = current_attorney&.id
    assign_double_entry_accounts(@entry)

    if restricted_withdrawal_blocked?(@entry)
      @entry.errors.add(:base, "RestrictedAccountGuard: withdrawal from court-blocked account requires order reference")
      render turbo_stream: turbo_stream.replace("ledger_entry_form", partial: "ledger_entries/form", locals: { entry: @entry }),
             status: :unprocessable_entity
      return
    end

    if @entry.save
      @conservatorship.check_bond_adequacy!
      respond_to do |format|
        format.turbo_stream
        format.html { redirect_to conservatorship_ledger_entries_path(@conservatorship), notice: "Ledger entry posted." }
      end
    else
      render :index, status: :unprocessable_entity
    end
  end

  # Allows solo practitioners to reclassify caregiver_reimbursement <-> personal_allowance
  # before generating the annual court accounting packet.
  def reclassify
    entry = @conservatorship.ledger_entries.find(params[:id])
    new_category = params.require(:category)

    unless WardLedger::AccountingRollup::DISBURSEMENT_CATEGORIES.include?(new_category)
      head :unprocessable_entity and return
    end

    entry.update!(
      reclassified_from: entry.category,
      category: new_category
    )

    respond_to do |format|
      format.turbo_stream { render turbo_stream: turbo_stream.replace(entry) }
      format.html { redirect_to conservatorship_ledger_entries_path(@conservatorship) }
    end
  end

  def import_csv
    if @conservatorship.firm.plaid_pilot_enabled? && params[:use_plaid] == "1"
      # TODO: enqueue PlaidSyncJob once read-only bank feed credentials are provisioned
      redirect_to conservatorship_ledger_entries_path(@conservatorship), alert: "Plaid pilot sync is not yet active for this account." and return
    end

    uploaded = params.require(:csv_file)
    # Enqueue Sidekiq CSV normalization worker
    BankCsvNormalizeJob.perform_later(@conservatorship.id, uploaded.read)
    redirect_to conservatorship_ledger_entries_path(@conservatorship), notice: "Statement CSV queued for normalization."
  end

  private

  def set_conservatorship
    @conservatorship = current_firm.conservatorships.find(params[:conservatorship_id])
  end

  def ledger_entry_params
    params.require(:ledger_entry).permit(
      :ward_asset_id, :posted_on, :entry_type, :schedule_code,
      :category, :memo, :amount_cents, :receipt_attachment_key
    )
  end

  def assign_double_entry_accounts(entry)
    if entry.entry_type == "receipt"
      entry.debit_account = "ward_estate_cash"
      entry.credit_account = "income_#{entry.category}"
    else
      entry.debit_account = "expense_#{entry.category}"
      entry.credit_account = "ward_estate_cash"
    end
  end

  def restricted_withdrawal_blocked?(entry)
    return false unless entry.entry_type == "disbursement"
    asset = entry.ward_asset
    asset.present? && asset.is_restricted? && asset.restricted_order_ref.blank?
  end
end
