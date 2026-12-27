defmodule Boleline.Kiln.TramwayIngest do
  @moduledoc false
  use GenServer
  require Logger

  import Ecto.Query
  alias Boleline.Repo
  alias Boleline.Billing.TallyLedger
  alias Phoenix.PubSub

  @ispm15_core_c 56.0
  @ispm15_hold_secs 1800
  @cm4_throttle_c 78.0
  @cm4_critical_c 84.0

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def ingest_mqtt_batch(gateway_serial, frames) when is_list(frames) do
    GenServer.cast(__MODULE__, {:mqtt_batch, gateway_serial, frames})
  end

  def recompute_sterilization(charge_id) do
    GenServer.call(__MODULE__, {:recompute_sterilization, charge_id})
  end

  @impl true
  def init(_opts) do
    state = %{
      gateway_cache: %{},
      aphis_ephyto_enabled: Application.get_env(:boleline, :aphis_ephyto_enabled, false),
      throttled_gateways: MapSet.new()
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:mqtt_batch, serial, frames}, state) do
    case fetch_gateway(serial, state) do
      {:ok, gw, state} ->
        sorted = Enum.sort_by(frames, & &1["ts"])
        state = check_cm4_thermal_state(gw, sorted, state)
        rows = Enum.map(sorted, &build_telemetry_row(gw, &1))

        Repo.insert_all("kiln_telemetry", rows,
          on_conflict: :nothing,
          conflict_target: [:gateway_id, :probe_channel, :seq_no, :time]
        )

        broadcast_latest(gw, sorted)

        sorted
        |> Enum.map(& &1["charge_id"])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.each(&evaluate_ispm15(&1, gw.mill_id, state))

        {:noreply, state}

      {:error, :unknown_gateway} ->
        Logger.warning("tramway_ingest dropped batch from unknown gateway serial=#{serial}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_call({:recompute_sterilization, charge_id}, _from, state) do
    case get_charge(charge_id) do
      nil -> {:reply, {:error, :not_found}, state}
      charge -> {:reply, evaluate_ispm15(charge.id, charge.mill_id, state), state}
    end
  end

  defp build_telemetry_row(gw, frame) do
    {:ok, ts, _} = DateTime.from_iso8601(frame["ts"])
    raw_core = frame["core_temp_c"] / 1

    # Wabash Barnwood runs legacy Type-K probes that read +0.6C hot above 50C.
    calibrated_core =
      if gw.mill_slug == "wabash-barnwood" and raw_core >= 50.0 do
        Float.round(raw_core - 0.6, 2)
      else
        raw_core
      end

    %{
      time: ts,
      gateway_id: gw.id,
      charge_id: frame["charge_id"] && Ecto.UUID.dump!(frame["charge_id"]),
      probe_channel: frame["probe_channel"] || 1,
      dry_bulb_c: frame["dry_bulb_c"] / 1,
      wet_bulb_c: frame["wet_bulb_c"] / 1,
      core_temp_c: calibrated_core,
      cm4_cpu_temp_c: frame["cm4_cpu_temp_c"],
      seq_no: frame["seq_no"]
    }
  end

  # August sawdust buildup inside mill enclosures pushes CM4 temps past 78C.
  defp check_cm4_thermal_state(gw, frames, state) do
    max_cpu =
      frames
      |> Enum.map(&(&1["cm4_cpu_temp_c"] || 0.0))
      |> Enum.max(fn -> 0.0 end)

    cond do
      max_cpu >= @cm4_critical_c ->
        Logger.error("CM4 critical thermal spike #{max_cpu}C on #{gw.nerves_serial}")
        update_gateway_health(gw.id, "thermal_critical", max_cpu, 90_000)
        publish_throttle_hint(gw, 90_000)
        PubSub.broadcast(Boleline.PubSub, "mill:#{gw.mill_id}:gateways", {:gateway_thermal_warning, %{serial: gw.nerves_serial, cpu_c: max_cpu, status: "thermal_critical"}})
        %{state | throttled_gateways: MapSet.put(state.throttled_gateways, gw.id)}

      max_cpu >= @cm4_throttle_c ->
        update_gateway_health(gw.id, "throttled", max_cpu, 60_000)
        publish_throttle_hint(gw, 60_000)
        PubSub.broadcast(Boleline.PubSub, "mill:#{gw.mill_id}:gateways", {:gateway_thermal_warning, %{serial: gw.nerves_serial, cpu_c: max_cpu, status: "throttled"}})
        %{state | throttled_gateways: MapSet.put(state.throttled_gateways, gw.id)}

      MapSet.member?(state.throttled_gateways, gw.id) ->
        update_gateway_health(gw.id, "online", max_cpu, 30_000)
        publish_throttle_hint(gw, 30_000)
        %{state | throttled_gateways: MapSet.delete(state.throttled_gateways, gw.id)}

      true ->
        update_gateway_health(gw.id, "online", max_cpu, gw.poll_interval_ms)
        state
    end
  end

  defp evaluate_ispm15(charge_id, mill_id, state) do
    charge = get_charge(charge_id)
    if is_nil(charge) or not is_nil(charge.ispm15_certified_at) do
      :already_certified
    else
      readings =
        from(t in "kiln_telemetry",
          where: t.charge_id == type(^charge_id, Ecto.UUID),
          order_by: [asc: t.time],
          select: %{time: t.time, core_temp_c: t.core_temp_c, channel: t.probe_channel}
        )
        |> Repo.all()

      # Driftless Salvage uses dual core probes in 12/4 beams; require min channel temp.
      grouped =
        readings
        |> Enum.group_by(& &1.time)
        |> Enum.sort_by(fn {ts, _} -> ts end, DateTime)
        |> Enum.map(fn {ts, pts} -> {ts, Enum.min_by(pts, & &1.core_temp_c).core_temp_c} end)

      case find_continuous_window(grouped, nil, @ispm15_core_c, @ispm15_hold_secs) do
        {:certified, certified_at} ->
          from(c in "kiln_charges", where: c.id == type(^charge_id, Ecto.UUID))
          |> Repo.update_all(set: [ispm15_certified_at: certified_at])

          updated = %{charge | ispm15_certified_at: certified_at}
          TallyLedger.record_kiln_certification(updated)
          PubSub.broadcast(Boleline.PubSub, "mill:#{mill_id}:telemetry", {:ispm15_certified, updated})
          maybe_queue_aphis_ephyto(updated, state)
          {:ok, certified_at}

        :pending ->
          :pending
      end
    end
  end

  defp find_continuous_window([], _start, _min_c, _req_secs), do: :pending
  defp find_continuous_window([{ts, temp} | rest], nil, min_c, req_secs) do
    if temp >= min_c, do: find_continuous_window(rest, ts, min_c, req_secs), else: find_continuous_window(rest, nil, min_c, req_secs)
  end
  defp find_continuous_window([{ts, temp} | rest], start_ts, min_c, req_secs) do
    if temp >= min_c do
      if DateTime.diff(ts, start_ts, :second) >= req_secs do
        {:certified, ts}
      else
        find_continuous_window(rest, start_ts, min_c, req_secs)
      end
    else
      find_continuous_window(rest, nil, min_c, req_secs)
    end
  end

  defp maybe_queue_aphis_ephyto(charge, %{aphis_ephyto_enabled: true}) do
    # TODO(roadmap-ephyto): serialize IPPC XML payload and POST to USDA APHIS ePhyto hub
    from(c in "kiln_charges", where: c.id == type(^charge.id, Ecto.UUID))
    |> Repo.update_all(set: [aphis_ephyto_status: "queued_draft"])
  end
  defp maybe_queue_aphis_ephyto(_charge, _state), do: :disabled

  defp fetch_gateway(serial, state) do
    case Map.get(state.gateway_cache, serial) do
      nil ->
        row =
          from(g in "kiln_gateways",
            join: m in "mills", on: m.id == g.mill_id,
            where: g.nerves_serial == ^serial,
            select: %{id: g.id, mill_id: g.mill_id, mill_slug: m.slug, nerves_serial: g.nerves_serial, poll_interval_ms: g.poll_interval_ms}
          )
          |> Repo.one()

        if row, do: {:ok, row, put_in(state.gateway_cache[serial], row)}, else: {:error, :unknown_gateway}

      gw -> {:ok, gw, state}
    end
  end

  defp get_charge(charge_id) do
    from(c in "kiln_charges",
      where: c.id == type(^charge_id, Ecto.UUID),
      select: %{id: c.id, mill_id: c.mill_id, gateway_id: c.gateway_id, charge_code: c.charge_code, total_board_feet: c.total_board_feet, ispm15_certified_at: c.ispm15_certified_at}
    )
    |> Repo.one()
  end

  defp update_gateway_health(gw_id, status, cpu_c, poll_ms) do
    from(g in "kiln_gateways", where: g.id == ^gw_id)
    |> Repo.update_all(set: [status: status, last_cpu_temp_c: cpu_c, poll_interval_ms: poll_ms, last_seen_at: DateTime.utc_now()])
  end

  defp publish_throttle_hint(gw, poll_ms) do
    PubSub.broadcast(Boleline.PubSub, "mqtt:outbound", {:publish, "boleline/v1/gateways/#{gw.nerves_serial}/cmd", %{poll_interval_ms: poll_ms}})
  end

  defp broadcast_latest(gw, sorted) do
    if last = List.last(sorted) do
      PubSub.broadcast(Boleline.PubSub, "mill:#{gw.mill_id}:telemetry", {:telemetry_tick, Map.put(last, "gateway_serial", gw.nerves_serial)})
    end
  end
end