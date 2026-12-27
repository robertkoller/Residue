defmodule SkepFlow.Contracts.AlmondDropV2 do
  @moduledoc false
  require Logger

  alias SkepFlow.Repo
  alias SkepFlow.Contracts.PollinationContract
  alias SkepFlow.Grading.ColonyInspection

  import Ecto.Query

  # 1.5% platform settlement take-rate on brokered pollination payouts
  @settlement_fee_bps 150
  @default_holdback_bps 5000

  @spec evaluate_escrow_release(binary()) :: {:ok, map()} | {:error, atom()}
  def evaluate_escrow_release(contract_id) do
    with %PollinationContract{} = contract <- Repo.get(PollinationContract, contract_id) || {:error, :not_found},
         {:ok, avg_frames, audited_pallets} <- compute_orchard_frame_average(contract) do
      gross_cents = contract.delivered_hive_count * contract.rate_per_hive_cents
      holdback_bps = contract.holdback_bps || @default_holdback_bps

      release_ratio =
        cond do
          avg_frames >= contract.required_avg_frames -> 1.0
          avg_frames >= contract.required_avg_frames - 1.0 -> 0.80
          true -> 0.0
        end

      escrow_pool_cents = div(gross_cents * holdback_bps, 10_000)
      releasable_cents = trunc(escrow_pool_cents * release_ratio)
      platform_fee_cents = div(releasable_cents * @settlement_fee_bps, 10_000)
      net_payout_cents = releasable_cents - platform_fee_cents

      splits =
        apply_broker_split_override(
          contract.broker_slug,
          net_payout_cents,
          contract.broker_split_overrides
        )

      {:ok,
       %{
         contract_id: contract.id,
         audited_pallets: audited_pallets,
         avg_frames: Float.round(avg_frames, 2),
         gross_cents: gross_cents,
         platform_fee_cents: platform_fee_cents,
         net_payout_cents: net_payout_cents,
         payout_splits: splits
       }}
    end
  end

  defp compute_orchard_frame_average(%PollinationContract{id: contract_id, orchard_polygon: poly}) do
    # PostGIS ST_Covers filters pallets actually dropped inside the contracted orchard block
    query =
      from i in ColonyInspection,
        join: p in "pallet_loads", on: p.id == i.pallet_load_id,
        join: y in "apiary_yards", on: y.id == p.current_yard_id,
        where: fragment("ST_Covers(?, ?)", ^poly, y.location),
        where: i.contract_id == ^contract_id,
        select: {avg(i.avg_frame_count), count(fragment("DISTINCT ?", p.id))}

    case Repo.one(query) do
      {nil, 0} -> {:error, :no_inspected_pallets_in_orchard}
      {avg, count} -> {:ok, Decimal.to_float(avg), count}
    end
  end

  # Workaround for brittle broker split-payout demands until v3 ledger rules ship
  defp apply_broker_split_override("pacific_nut_brokers", net_cents, _overrides) do
    # Pacific Nut takes 8% flat off the top before splitting 60/40 between grower & beekeeper
    broker_cut = div(net_cents * 800, 10_000)
    remainder = net_cents - broker_cut
    [%{role: :broker, cents: broker_cut}, %{role: :apiary, cents: remainder}]
  end

  defp apply_broker_split_override("valley_gold_orchards", net_cents, %{"custom_fee_cents" => fee}) when is_integer(fee) do
    Logger.info("Applying Valley Gold manual flat-fee override: #{fee} cents")
    [%{role: :broker, cents: min(fee, net_cents)}, %{role: :apiary, cents: max(net_cents - fee, 0)}]
  end

  defp apply_broker_split_override(_slug, net_cents, %{"broker_bps" => bps}) when is_integer(bps) and bps in 0..2500 do
    broker_cut = div(net_cents * bps, 10_000)
    [%{role: :broker, cents: broker_cut}, %{role: :apiary, cents: net_cents - broker_cut}]
  end

  defp apply_broker_split_override(_slug, net_cents, _overrides) do
    [%{role: :apiary, cents: net_cents}]
  end
end
