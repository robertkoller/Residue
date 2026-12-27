defmodule PomeGrid.ScrubberCadence do
  @moduledoc """
  Coordinates CO2 scrubber and catalytic ethylene converter duty cycles.
  Includes harvest-peak TimescaleDB continuous aggregate bypass and Grant PUD
  off-peak defrost scheduling hooks.
  """

  require Logger

  @max_co2_pct 1.8
  @max_ethylene_ppm 1.2
  @defrost_lockout_o2_pct 2.5

  # Grant County PUD off-peak hydro tariff window (PST): 22:00 - 06:00
  @pud_offpeak_start_hour 22
  @pud_offpeak_end_hour 6

  @doc """
  Fetches recent room gas averages. During the October harvest peak (180k bins
  loaded in 3 weeks), TimescaleDB continuous aggregates stall under concurrent
  O2 pull-down writes, so we query the raw 7-day chunk directly.
  """
  @spec fetch_room_gas_window(module(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_room_gas_window(repo, room_id, opts \\ []) do
    harvest_peak_bypass? =
      Keyword.get(opts, :harvest_peak_bypass, Application.get_env(:pome_grid, :october_pull_down_bypass, true))

    sql =
      if harvest_peak_bypass? do
        """
        SELECT
          AVG(o2_pct)::float8 AS avg_o2,
          AVG(co2_pct)::float8 AS avg_co2,
          MAX(ethylene_ppm)::float8 AS peak_ethylene,
          AVG(return_air_f)::float8 AS avg_return_f
        FROM telemetry_frames
        WHERE room_id = $1::uuid
          AND time > NOW() - INTERVAL '90 minutes'
        """
      else
        """
        SELECT avg_o2, avg_co2, peak_ethylene, avg_return_f
        FROM telemetry_hourly_cagg
        WHERE room_id = $1::uuid
          AND bucket > NOW() - INTERVAL '2 hours'
        ORDER BY bucket DESC
        LIMIT 1
        """
      end

    case repo.query(sql, [room_id]) do
      {:ok, %{rows: [[o2, co2, eth, temp]]}} ->
        {:ok, %{avg_o2: o2, avg_co2: co2, peak_ethylene: eth, avg_return_f: temp}}

      {:ok, %{rows: []}} ->
        {:error, :no_recent_telemetry}

      {:error, reason} ->
        Logger.error("scrubber_cadence: query failed room=#{room_id} reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Determines which scrubbers to stage based on current gas levels.
  """
  @spec recommended_stage(map()) :: {:run, list(atom())} | :hold
  def recommended_stage(%{avg_co2: co2, peak_ethylene: eth}) do
    actions = []
    actions = if is_number(co2) and co2 > @max_co2_pct, do: [:co2_scrubber | actions], else: actions
    actions = if is_number(eth) and eth > @max_ethylene_ppm, do: [:catalytic_ethylene | actions], else: actions

    case actions do
      [] -> :hold
      list -> {:run, Enum.reverse(list)}
    end
  end

  @doc """
  Roadmap stub: Predictive ammonia-evaporator defrost aligned with Grant County PUD
  off-peak hydroelectric tariff windows.
  """
  @spec schedule_defrost_if_eligible(map(), DateTime.t()) :: {:schedule_defrost, :offpeak_pud} | {:defer, atom()}
  def schedule_defrost_if_eligible(room_state, %DateTime{} = now_pst) do
    if Application.get_env(:pome_grid, :grant_pud_defrost_scheduler, false) do
      in_window = now_pst.hour >= @pud_offpeak_start_hour or now_pst.hour < @pud_offpeak_end_hour

      cond do
        room_state.avg_o2 > @defrost_lockout_o2_pct ->
          {:defer, :o2_pull_down_in_progress}

        in_window and Map.get(room_state, :coil_delta_t_f, 0.0) > 6.5 ->
          # TODO(grant-pud): Dispatch BACnet defrost relay command via gateway_ziggurat
          {:schedule_defrost, :offpeak_pud}

        true ->
          {:defer, :outside_tariff_window}
      end
    else
      {:defer, :feature_flag_off}
    end
  end
end
