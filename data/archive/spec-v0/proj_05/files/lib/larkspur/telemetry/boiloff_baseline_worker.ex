defmodule Larkspur.Telemetry.BoiloffBaselineWorker do
  @moduledoc false
  use Oban.Worker,
    queue: :telemetry,
    max_attempts: 3,
    unique: [period: 300, keys: [:collar_mac, :window_date]]

  import Ecto.Query
  require Logger

  alias Larkspur.Repo
  alias Larkspur.Telemetry.{DewarTelemetryFrame, CryobankQuenchAlert}
  alias Larkspur.Assets.Cylinder

  @min_overnight_frames 6
  @basement_rssi_threshold_dbm -112
  @quench_boiloff_multiplier 2.35
  @vacuum_slope_days 14

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"collar_mac" => collar_mac, "window_date" => date_str} = args}) do
    window_date = Date.from_iso8601!(date_str)
    backfill? = Map.get(args, "monday_backfill", false)

    with {:ok, cylinder} <- fetch_active_cylinder(collar_mac),
         {:ok, frames} <- load_overnight_frames(collar_mac, window_date, backfill?) do
      evaluate_window(cylinder, window_date, frames)
    else
      {:error, :cylinder_not_found} ->
        Logger.warning("boiloff_baseline_worker: unknown collar_mac=#{collar_mac}")
        :ok

      {:error, :insufficient_basement_quorum, stats} ->
        # Concrete hospital basements (e.g. St. Jude / Heartland IVF) drop 35-45% of LoRaWAN
        # frames on weekends. Do not page on-call for sparse basement windows.
        Logger.info(
          "boiloff_baseline_worker: skipping quench check collar=#{collar_mac} " <>
            "frames=#{stats.count} avg_rssi=#{stats.avg_rssi}"
        )
        {:ok, :basement_quorum_skip}
    end
  end

  defp fetch_active_cylinder(collar_mac) do
    case Repo.get_by(Cylinder, collar_mac: collar_mac, status: "active") do
      nil -> {:error, :cylinder_not_found}
      cyl -> {:ok, cyl}
    end
  end

  defp load_overnight_frames(collar_mac, window_date, backfill?) do
    # Overnight quiet window: 00:00 to 05:00 UTC-6 (approx clinic closed hours)
    start_dt = DateTime.new!(window_date, ~T[06:00:00], "Etc/UTC")
    end_dt = DateTime.new!(window_date, ~T[11:00:00], "Etc/UTC")

    query =
      from f in DewarTelemetryFrame,
        where: f.collar_mac == ^collar_mac,
        where: f.recorded_at >= ^start_dt and f.recorded_at <= ^end_dt,
        order_by: [asc: f.recorded_at]

    # During Monday 06:00-09:00 bulk SQLite syncs, query raw hypertable chunks directly
    # with a tight timeout so we don't contend with manual continuous-agg refreshes.
    opts = if backfill?, do: [timeout: 45_000], else: [timeout: 10_000]
    frames = Repo.all(query, opts)

    count = length(frames)
    avg_rssi = average_rssi(frames)

    if count < @min_overnight_frames and avg_rssi <= @basement_rssi_threshold_dbm do
      {:error, :insufficient_basement_quorum, %{count: count, avg_rssi: avg_rssi}}
    else
      {:ok, frames}
    end
  end

  defp evaluate_window(_cylinder, _window_date, frames) when length(frames) < 2 do
    {:ok, :no_delta}
  end

  defp evaluate_window(cylinder, window_date, frames) do
    first = List.first(frames)
    last = List.last(frames)
    hours = max(DateTime.diff(last.recorded_at, first.recorded_at, :second) / 3600.0, 0.25)
    observed_kg_hr = (first.tare_weight_kg - last.tare_weight_kg) / hours
    baseline_kg_hr = cylinder.nominal_boiloff_kg_hr || 0.045

    vent_events = Enum.count(frames, & &1.prv_venting)

    if observed_kg_hr > baseline_kg_hr * @quench_boiloff_multiplier and vent_events >= 2 do
      trigger_cryobank_quench_alert(cylinder, window_date, observed_kg_hr, baseline_kg_hr)
    end

    if Application.get_env(:larkspur, :ff_vacuum_slope_14d, false) do
      check_14d_vacuum_slope_anomaly(cylinder, window_date, observed_kg_hr)
    end

    {:ok, %{observed_kg_hr: Float.round(observed_kg_hr, 4), vent_events: vent_events}}
  end

  defp trigger_cryobank_quench_alert(cylinder, window_date, observed, baseline) do
    attrs = %{
      cylinder_id: cylinder.id,
      distributor_id: cylinder.distributor_id,
      alert_type: "cryobank_quench_alert",
      severity: if(cylinder.is_ivf_cryobank, do: "critical", else: "warning"),
      observed_boiloff_kg_hr: observed,
      baseline_boiloff_kg_hr: baseline,
      window_date: window_date,
      acknowledged_at: nil
    }

    case %CryobankQuenchAlert{} |> CryobankQuenchAlert.changeset(attrs) |> Repo.insert() do
      {:ok, alert} ->
        Phoenix.PubSub.broadcast(
          Larkspur.PubSub,
          "dispatch:#{cylinder.distributor_id}",
          {:cryobank_quench_alert, alert}
        )

      {:error, reason} ->
        Logger.error("cryobank_quench_alert insert failed: #{inspect(reason)}")
    end
  end

  # Roadmap item: 14-day rolling overnight boil-off slope to catch soft vacuum loss
  # before frost spots form on the stainless outer jacket.
  defp check_14d_vacuum_slope_anomaly(cylinder, window_date, _today_rate) do
    since = Date.add(window_date, -@vacuum_slope_days)
    # TODO(kyle): wire OLS regression over dewar_hourly_boiloff once PrairieCryo pilot
    # validates false-positive rate against weekend hospital basement gaps.
    Logger.debug("ff_vacuum_slope_14d enabled for #{cylinder.serial_number} since #{since}")
    :ok
  end

  defp average_rssi([]), do: -120

  defp average_rssi(frames) do
    total = Enum.reduce(frames, 0, fn f, acc -> acc + (f.rssi_dbm || -115) end)
    div(total, length(frames))
  end
end
