defmodule PomeGrid.PackoutSplitter do
  @moduledoc """
  Computes grower packout grade-out settlements, cooperative moisture-shrink
  allocations, and ACH clearing fees ($0.0015 / dollar = 15 bps).
  """

  require Logger

  @clearing_fee_bps 15
  @default_bin_weight_lbs 900.0

  # Expected moisture shrink ranges over 9 months in CA storage
  @max_expected_shrink_pct 0.042

  @type shrink_mode :: :pro_rata_grade | :absorb_up_to_3pct | :cap_cull_at_received

  @doc """
  Calculates net grower settlement including moisture-loss shrink allocation.
  Addresses cooperative disputes where 2-4% CA moisture loss was previously
  billed entirely to grower cull weight.
  """
  @spec settle_lot(map(), shrink_mode()) :: {:ok, map()} | {:error, term()}
  def settle_lot(lot_params, shrink_mode \\ :pro_rata_grade) do
    %{received_net_lbs: received_lbs, packed_lbs: packed_lbs, raw_cull_lbs: raw_cull_lbs, grade_value_cents: gross_cents} =
      lot_params

    if received_lbs <= 0 or packed_lbs < 0 or raw_cull_lbs < 0 do
      {:error, :invalid_weights}
    else
      unaccounted_shrink = max(received_lbs - (packed_lbs + raw_cull_lbs), 0.0)
      shrink_pct = unaccounted_shrink / received_lbs

      if shrink_pct > @max_expected_shrink_pct do
        Logger.warning(
          "packout_splitter: lot=#{Map.get(lot_params, :lot_id)} shrink=#{Float.round(shrink_pct * 100, 2)}% exceeds gala_brix_oracle ceiling"
        )
      end

      {adjusted_cull_lbs, moisture_shrink_lbs} =
        allocate_moisture_shrink(received_lbs, packed_lbs, raw_cull_lbs, unaccounted_shrink, shrink_mode)

      clearing_fee_cents = div(gross_cents * @clearing_fee_bps + 5_000, 10_000)
      net_payout_cents = max(gross_cents - clearing_fee_cents, 0)

      {:ok,
       %{
         lot_id: Map.get(lot_params, :lot_id),
         shrink_rule_applied: Atom.to_string(shrink_mode),
         packed_lbs: Float.round(packed_lbs * 1.0, 2),
         cull_lbs: Float.round(adjusted_cull_lbs * 1.0, 2),
         moisture_shrink_lbs: Float.round(moisture_shrink_lbs * 1.0, 2),
         gross_payout_cents: gross_cents,
         clearing_fee_cents: clearing_fee_cents,
         net_payout_cents: net_payout_cents,
         estimated_bins: Float.round(received_lbs / @default_bin_weight_lbs, 1)
       }}
    end
  end

  defp allocate_moisture_shrink(_recv, _packed, raw_cull, shrink, :pro_rata_grade) do
    # Cooperative absorbs moisture evaporation; grower is not penalized as cull
    {raw_cull, shrink}
  end

  defp allocate_moisture_shrink(recv, _packed, raw_cull, shrink, :absorb_up_to_3pct) do
    absorbed_cap = recv * 0.03

    if shrink <= absorbed_cap do
      {raw_cull, shrink}
    else
      excess_assigned_to_cull = shrink - absorbed_cap
      {raw_cull + excess_assigned_to_cull, absorbed_cap}
    end
  end

  defp allocate_moisture_shrink(recv, packed, raw_cull, shrink, :cap_cull_at_received) do
    max_cull = max(recv - packed, 0.0)
    {min(raw_cull, max_cull), shrink}
  end

  @doc """
  Roadmap stub: ingest Compac / Aweta optical sorter defect-camera CSV lines
  directly into packout_splitter grade buckets.
  """
  @spec parse_optical_sorter_frame(String.t(), :compac | :aweta) :: {:ok, map()} | {:disabled, :sorter_ingest_off} | {:error, term()}
  def parse_optical_sorter_frame(csv_line, vendor) do
    if Application.get_env(:pome_grid, :compac_aweta_defect_stream, false) do
      case {vendor, String.split(String.trim(csv_line), ",") } do
        {:compac, [lot_id, grade, weight_str, blemish_pct_str | _rest]} ->
          with {weight, ""} <- Float.parse(weight_str),
               {blemish, ""} <- Float.parse(blemish_pct_str) do
            {:ok, %{lot_id: lot_id, grade: grade, weight_lbs: weight, blemish_pct: blemish}}
          else
            _ -> {:error, :malformed_compac_row}
          end

        {:aweta, _cols} ->
          # TODO(aweta-v4): Map Aweta optical camera defect bitmask columns (russet vs stem-puncture)
          {:error, :aweta_parser_not_implemented}

        _ ->
          {:error, :unsupported_sorter_format}
      end
    else
      {:disabled, :sorter_ingest_off}
    end
  end
end
