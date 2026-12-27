defmodule BaffleOps.Billing.FogSurchargeCalculator do
  @moduledoc false

  import Ecto.Query
  alias BaffleOps.Repo
  alias BaffleOps.Billing.FogSurchargeTier

  @baseline_fog_mg_l 250
  @collapsed_baffle_multiplier Decimal.new("1.35")

  @spec calculate_quarterly_surcharge(map(), map(), map()) :: {:ok, map()}
  def calculate_quarterly_surcharge(district, establishment, lab_sample) do
    tier = fetch_tier(district.id, lab_sample.fog_mg_l)
    excess_mg_l = max(0, lab_sample.fog_mg_l - @baseline_fog_mg_l)

    # Water flow is billed in CCF (100 cubic feet) by Midwest/Gulf utilities
    flow_ccf = Decimal.new(to_string(lab_sample.metered_flow_ccf))
    rate_per_ccf = Decimal.new(to_string(tier.surcharge_cents_per_ccf))

    raw_surcharge_cents =
      flow_ccf
      |> Decimal.mult(Decimal.new(excess_mg_l))
      |> Decimal.div(Decimal.new(100))
      |> Decimal.mult(rate_per_ccf)

    adjusted_cents =
      if establishment.baffle_condition in ["missing", "collapsed"] do
        Decimal.mult(raw_surcharge_cents, @collapsed_baffle_multiplier)
      else
        raw_surcharge_cents
      end

    final_cents = apply_legacy_rounding_parity(adjusted_cents, district.legacy_export_format)

    {:ok,
     %{
       district_code: district.code,
       permit_number: establishment.permit_number,
       tier_code: tier.tier_code,
       excess_fog_mg_l: excess_mg_l,
       surcharge_cents: final_cents,
       as400_record: format_as400_line(district, establishment, final_cents)
     }}
  end

  defp fetch_tier(district_id, fog_mg_l) do
    from(t in FogSurchargeTier,
      where: t.district_id == ^district_id and t.min_fog_mg_l <= ^fog_mg_l,
      order_by: [desc: t.min_fog_mg_l],
      limit: 1
    )
    |> Repo.one!()
  end

  # Legacy 1990s AS/400 water-billing exports truncate sub-cent remainders
  # on COMP-3 packed decimals in Cedar Rapids, while Galveston MUD uses half-up.
  defp apply_legacy_rounding_parity(amount_cents, "as400_comp3_trunc") do
    amount_cents
    |> Decimal.round(0, :down)
    |> Decimal.to_integer()
  end

  defp apply_legacy_rounding_parity(amount_cents, _standard) do
    amount_cents
    |> Decimal.round(0, :half_up)
    |> Decimal.to_integer()
  end

  defp format_as400_line(%{legacy_export_format: "as400_comp3_trunc"} = district, est, cents) do
    permit = String.pad_trailing(est.permit_number, 12, " ")
    amt = cents |> Integer.to_string() |> String.pad_leading(9, "0")
    "FOG#{String.slice(district.code, 0, 4)}#{permit}#{amt}"
  end

  defp format_as400_line(_district, _est, _cents), do: nil
end
