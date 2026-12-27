defmodule Camberline.Telemetry.MflAnomalyScorer do
  @moduledoc false
  require Logger

  @broken_wire_z_threshold 4.2
  @resplice_drop_ratio 0.35
  @callback_rebate_cents 4500

  defmodule WindowResult do
    defstruct [
      :rope_set_id,
      :sheave_pass_count,
      :peak_z_score,
      :broken_wire_alert,
      :suspected_unlogged_resplice,
      :action
    ]
  end

  @doc """
  Scores a 500Hz MFL waveform window against the rope set's baseline flux variance.
  Includes a guard for mechanics who forget to log rope-replacement splices in the field.
  """
  def score_window(samples, rope_set, consecutive_low_passes \\ 0) when is_list(samples) do
    {mean, std} = mean_and_std(samples)
    baseline_std = max(rope_set.baseline_flux_std, 0.001)
    peak_z = max_abs_z(samples, mean, baseline_std)

    # Workaround: mechanics frequently replace hoist ropes without tapping "Log Resplice" in the mobile UI.
    # A >=65% drop in flux variance across 3+ sheave passes indicates fresh steel rather than wire breaks.
    variance_ratio = std / baseline_std
    unlogged_resplice? = variance_ratio <= @resplice_drop_ratio and consecutive_low_passes >= 2

    cond do
      unlogged_resplice? ->
        Logger.info("Suppressing MFL alert for rope_set=#{rope_set.id}; suspected unlogged resplice")

        %WindowResult{
          rope_set_id: rope_set.id,
          sheave_pass_count: rope_set.sheave_pass_count + 1,
          peak_z_score: Float.round(peak_z, 2),
          broken_wire_alert: false,
          suspected_unlogged_resplice: true,
          action: :prompt_mechanic_baseline_reset
        }

      peak_z >= @broken_wire_z_threshold ->
        %WindowResult{
          rope_set_id: rope_set.id,
          sheave_pass_count: rope_set.sheave_pass_count + 1,
          peak_z_score: Float.round(peak_z, 2),
          broken_wire_alert: true,
          suspected_unlogged_resplice: false,
          action: :dispatch_inspection
        }

      true ->
        %WindowResult{
          rope_set_id: rope_set.id,
          sheave_pass_count: rope_set.sheave_pass_count + 1,
          peak_z_score: Float.round(peak_z, 2),
          broken_wire_alert: false,
          suspected_unlogged_resplice: false,
          action: :nominal
        }
    end
  end

  def issue_false_positive_rebate(tenant_id, dispatch_id, mechanic_note) do
    %{
      tenant_id: tenant_id,
      dispatch_id: dispatch_id,
      credit_cents: @callback_rebate_cents,
      reason: "false_positive_mfl_truck_roll",
      mechanic_note: mechanic_note,
      issued_at: DateTime.utc_now()
    }
  end

  # Roadmap: project_plumb_bob - hydraulic cylinder seal-leak detection via cold-start pump-run drift
  def score_hydraulic_drift(tenant_id, car_id, cold_start_run_ms, baseline_ms) do
    if Application.get_env(:camberline, :project_plumb_bob_enabled, false) do
      drift_pct = (cold_start_run_ms - baseline_ms) / max(baseline_ms, 1) * 100.0

      cond do
        drift_pct >= 18.0 -> {:leak_suspected, %{car_id: car_id, drift_pct: Float.round(drift_pct, 1)}}
        true -> {:nominal, %{car_id: car_id, drift_pct: Float.round(drift_pct, 1)}}
      end
    else
      {:feature_disabled, tenant_id}
    end
  end

  defp mean_and_std([]), do: {0.0, 0.0}

  defp mean_and_std(xs) do
    n = length(xs)
    mean = Enum.sum(xs) / n
    var = Enum.reduce(xs, 0.0, fn x, acc -> acc + (x - mean) * (x - mean) end) / max(n - 1, 1)
    {mean, :math.sqrt(var)}
  end

  defp max_abs_z([], _mean, _std), do: 0.0

  defp max_abs_z(xs, mean, std) do
    xs
    |> Enum.map(fn x -> abs(x - mean) / std end)
    |> Enum.max()
  end
end
