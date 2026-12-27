defmodule BaffleOps.Manifests.HaulerDripReconciler do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias BaffleOps.Repo
  alias BaffleOps.Manifests.{GreaseManifestLedger, HaulerTruck}

  @manifest_custody_fee_cents 125
  @min_transit_minutes 18
  @capacity_overrun_tolerance 1.08
  @max_offline_skew_hours 72

  @type evasion_flag ::
          :batched_load_evasion
          | :capacity_overrun
          | :falsified_timestamp
          | :missing_rendering_drop

  @spec reconcile_truck_window(Ecto.UUID.t(), DateTime.t(), DateTime.t()) ::
          {:ok, map()} | {:error, term()}
  def reconcile_truck_window(hauler_truck_id, window_start, window_end) do
    with %HaulerTruck{} = truck <- Repo.get(HaulerTruck, hauler_truck_id) do
      events =
        from(m in GreaseManifestLedger,
          where:
            m.hauler_truck_id == ^hauler_truck_id and
              m.pumped_at >= ^window_start and
              m.pumped_at <= ^window_end,
          order_by: [asc: m.pumped_at, asc: m.inserted_at]
        )
        |> Repo.all()

      {flags, running_gallons} = scan_custody_chain(events, truck)
      billable_count = Enum.count(events, &(&1.event_type == "pump_out"))

      {:ok,
       %{
         hauler_truck_id: truck.id,
         hauler_dot_number: truck.dot_number,
         manifest_count: billable_count,
         custody_fees_due_cents: billable_count * @manifest_custody_fee_cents,
         unreconciled_gallons: running_gallons,
         evasion_flags: Enum.uniq(flags)
       }}
    else
      nil -> {:error, :truck_not_found}
    end
  end

  defp scan_custody_chain(events, truck) do
    offline_pwa_enabled? =
      Application.get_env(:baffle_ops, :feature_flags, [])[:offline_weighbridge_pwa] == true

    Enum.reduce(events, {[], 0, nil}, fn event, {flags, load_gal, prev_pump} ->
      flags = check_timestamp_skew(event, offline_pwa_enabled?, flags)

      case event.event_type do
        "pump_out" ->
          next_load = load_gal + (event.gallons_pumped || 0)
          flags = check_batching_evasion(event, prev_pump, flags)
          flags = check_tank_overflow(next_load, truck.rated_capacity_gallons, flags)
          {flags, next_load, event}

        "rendering_plant_drop" ->
          # Weighbridge drop resets estimated load; small heel remains in vacuum tank
          remaining = max(0, load_gal - (event.gallons_discharged || load_gal))
          {flags, remaining, prev_pump}

        _other ->
          {flags, load_gal, prev_pump}
      end
    end)
    |> then(fn {flags, remaining_gal, _prev} ->
      flags =
        if remaining_gal > round(truck.rated_capacity_gallons * 0.25) do
          [:missing_rendering_drop | flags]
        else
          flags
        end

      {flags, remaining_gal}
    end)
  end

  defp check_batching_evasion(_event, nil, flags), do: flags

  defp check_batching_evasion(event, prev_pump, flags) do
    same_site? = event.establishment_id == prev_pump.establishment_id
    minutes_apart = DateTime.diff(event.pumped_at, prev_pump.pumped_at, :minute)

    # Haulers occasionally batch 3 nearby strip-mall traps onto one manifest
    # and stagger timestamps by 5-10 min to dodge the $1.25 per-manifest fee.
    if not same_site? and minutes_apart < @min_transit_minutes do
      Logger.warning("Suspected batched load evasion on truck #{event.hauler_truck_id}")
      [:batched_load_evasion | flags]
    else
      flags
    end
  end

  defp check_tank_overflow(load_gal, rated_capacity, flags) do
    if load_gal > round(rated_capacity * @capacity_overrun_tolerance) do
      [:capacity_overrun | flags]
    else
      flags
    end
  end

  defp check_timestamp_skew(event, offline_pwa_enabled?, flags) do
    skew_hours = DateTime.diff(event.inserted_at, event.pumped_at, :hour)

    cond do
      event.received_at && DateTime.compare(event.pumped_at, event.received_at) == :gt ->
        [:falsified_timestamp | flags]

      not offline_pwa_enabled? and skew_hours > @max_offline_skew_hours ->
        [:falsified_timestamp | flags]

      true ->
        # TODO(pwa-sync): verify signed weighbridge nonce when offline_weighbridge_pwa ships
        flags
    end
  end
end
