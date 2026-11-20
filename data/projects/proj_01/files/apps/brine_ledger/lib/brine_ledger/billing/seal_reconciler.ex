defmodule BrineLedger.Billing.SealReconciler do
  @moduledoc false
  require Logger

  alias BrineLedger.TenantStore

  @facility_fee_cents 39_000
  @seal_rate_mills 15
  @gateway_lease_months 24

  def reconcile_netsuite_webhook(tenant_id, payload) do
    fulfillment_id = Map.fetch!(payload, "itemFulfillmentId")
    invoice_id = Map.get(payload, "invoiceId")
    sales_order_ref = Map.fetch!(payload, "salesOrderRef")
    lines = Map.get(payload, "items", [])

    results =
      Enum.map(lines, fn line ->
        reconcile_line(tenant_id, invoice_id, fulfillment_id, sales_order_ref, line)
      end)

    maybe_emit_edi_856(tenant_id, payload, results)
    {:ok, results}
  end

  defp reconcile_line(tenant_id, invoice_id, fulfillment_id, sales_order_ref, line) do
    gtin = Map.fetch!(line, "caseGtin")
    batch_id = Map.get(line, "crocklineBatchId")
    qty_fulfilled_this_event = trunc(Map.get(line, "quantityFulfilled", 0))
    cumulative_shipped = Map.get(line, "cumulativeShippedOnOrder")

    # NetSuite splits partial-pallet shipments into multiple fulfillment webhooks
    # that still echo the parent sales order quantityOrdered. Guard against
    # double-billing backordered cases when pallet #2 ships days later.
    already_recorded_for_fulfillment =
      TenantStore.seal_exists_for_fulfillment?(tenant_id, fulfillment_id, gtin)

    if already_recorded_for_fulfillment do
      {:skipped_duplicate, fulfillment_id, gtin}
    else
      already_billed_on_so = TenantStore.sum_billed_cases_for_order(tenant_id, sales_order_ref, gtin)

      billable_cases =
        case cumulative_shipped do
          nil ->
            qty_fulfilled_this_event

          total when is_integer(total) ->
            max(0, total - already_billed_on_so)
        end

      if billable_cases > 0 do
        seal_row = %{
          batch_id: batch_id,
          seal_code: build_seal_code(sales_order_ref, fulfillment_id, gtin),
          case_gtin: gtin,
          invoice_id: invoice_id,
          netsuite_fulfillment_id: fulfillment_id,
          sales_order_ref: sales_order_ref,
          cases_billed: billable_cases,
          unit_rate_mills: @seal_rate_mills,
          is_backorder_split: already_billed_on_so > 0,
          reconciled_at: DateTime.utc_now()
        }

        TenantStore.insert_compliance_seal(tenant_id, seal_row)
      else
        Logger.info("Zero net cases on split fulfillment #{fulfillment_id} for SO #{sales_order_ref}")
        {:noop_backorder_balanced, gtin}
      end
    end
  end

  def calculate_monthly_statement(tenant_id, year, month) do
    {start_dt, end_dt} = month_bounds(year, month)
    seals = TenantStore.list_seals_in_range(tenant_id, start_dt, end_dt)
    leases = TenantStore.list_active_gateway_leases(tenant_id)

    total_cases = Enum.reduce(seals, 0, fn s, acc -> acc + s.cases_billed end)
    seal_mills = total_cases * @seal_rate_mills
    # Half-up rounding from tenths of a cent (mills) to whole cents
    seal_cents = div(seal_mills + 5, 10)

    lease_warnings =
      Enum.filter(leases, fn lease ->
        months_elapsed(lease.installed_at, end_dt) < @gateway_lease_months and
          lease.status == "pending_decommission"
      end)

    %{
      tenant_id: tenant_id,
      period: "#{year}-#{String.pad_leading(Integer.to_string(month), 2, "0")}",
      facility_fee_cents: @facility_fee_cents,
      reconciled_cases: total_cases,
      compliance_seal_cents: seal_cents,
      gateway_hardware_cents: 0,
      total_due_cents: @facility_fee_cents + seal_cents,
      early_lease_terminations: Enum.map(lease_warnings, & &1.gateway_eui)
    }
  end

  defp maybe_emit_edi_856(tenant_id, payload, _results) do
    flags = Application.get_env(:brine_ledger, :features, [])
    trading_partner = Map.get(payload, "tradingPartnerCode")

    if Keyword.get(flags, :edi_856_asn, false) and trading_partner in ["COSTCO_DC", "WFM_REGIONAL"] do
      # TODO: build X12 856 HL hierarchy with GS1-128 SSCC pallet barcodes
      Logger.debug("Queued stub EDI 856 ASN for #{tenant_id} -> #{trading_partner}")
      :queued_stub
    else
      :disabled
    end
  end

  defp build_seal_code(so_ref, fulfillment_id, gtin) do
    raw = "#{so_ref}:#{fulfillment_id}:#{gtin}"
    digest = :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    "CL-#{digest}"
  end

  defp month_bounds(year, month) do
    {:ok, start_date} = Date.new(year, month, 1)
    end_date = Date.end_of_month(start_date)
    {DateTime.new!(start_date, ~T[00:00:00], "Etc/UTC"), DateTime.new!(end_date, ~T[23:59:59], "Etc/UTC")}
  end

  defp months_elapsed(installed_at, as_of) do
    div(DateTime.diff(as_of, installed_at, :second), 2_592_000)
  end
end
