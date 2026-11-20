defmodule BrineLedger.ToteTwin.VesselState do
  @moduledoc false
  use GenServer
  require Logger

  alias BrineLedger.TenantStore

  @fda_critical_ph 4.60
  @high_salinity_pct 8.0
  @drift_recal_days 10
  @downsample_window_sec 300
  @mv_fouling_threshold 42.0

  defstruct [
    :tenant_id,
    :vessel_id,
    :batch_id,
    :material,
    :cert_profile,
    :last_batch_cert,
    :salinity_pct,
    :probe_calibrated_at,
    :last_persisted_at,
    :last_mv,
    consecutive_high_ph: 0,
    alarm_state: :nominal,
    window_samples: []
  ]

  def start_link(opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    vessel_id = Keyword.fetch!(opts, :vessel_id)
    GenServer.start_link(__MODULE__, opts, name: via_tuple(tenant_id, vessel_id))
  end

  def via_tuple(tenant_id, vessel_id) do
    {:via, Registry, {BrineLedger.ToteTwin.Registry, {tenant_id, vessel_id}}}
  end

  def push_reading(tenant_id, vessel_id, reading) do
    GenServer.cast(via_tuple(tenant_id, vessel_id), {:reading, reading})
  end

  def start_batch(tenant_id, vessel_id, batch_attrs) do
    GenServer.call(via_tuple(tenant_id, vessel_id), {:start_batch, batch_attrs})
  end

  def record_calibration(tenant_id, vessel_id, cal_at \\ DateTime.utc_now()) do
    GenServer.call(via_tuple(tenant_id, vessel_id), {:calibrated, cal_at})
  end

  @impl true
  def init(opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    vessel_id = Keyword.fetch!(opts, :vessel_id)

    snapshot = TenantStore.load_vessel_snapshot(tenant_id, vessel_id)

    state = %__MODULE__{
      tenant_id: tenant_id,
      vessel_id: vessel_id,
      batch_id: snapshot.active_batch_id,
      material: snapshot.material,
      cert_profile: snapshot.cert_profile,
      last_batch_cert: snapshot.last_batch_cert,
      salinity_pct: snapshot.salinity_pct || 0.0,
      probe_calibrated_at: snapshot.probe_calibrated_at
    }

    {:ok, state}
  end

  @impl true
  def handle_cast({:reading, reading}, state) do
    days_since_cal = cal_age_days(state.probe_calibrated_at, reading.recorded_at)
    high_salinity_mash? = (state.salinity_pct || 0.0) >= @high_salinity_pct
    mv_jump = if state.last_mv, do: abs(reading.mv_signal - state.last_mv), else: 0.0

    # 8%+ NaCl habanero mash coats the KCl reference junction after ~10-14 days,
    # throwing spurious >4.60 spikes. Quarantine single spikes before paging QA.
    suspect_drift? =
      high_salinity_mash? and days_since_cal >= @drift_recal_days and
        (mv_jump >= @mv_fouling_threshold or reading.quality_flag == "drift_suspect")

    {next_high_count, next_alarm} =
      cond do
        reading.ph_compensated <= @fda_critical_ph ->
          {0, :nominal}

        suspect_drift? and state.consecutive_high_ph == 0 ->
          Logger.warning("Suspect junction drift on #{state.tenant_id}/#{state.vessel_id} (#{days_since_cal}d)")
          {1, :recal_warning}

        true ->
          {state.consecutive_high_ph + 1, :fda_critical_breach}
      end

    if next_alarm == :fda_critical_breach and state.alarm_state != :fda_critical_breach do
      BrineLedger.Alerts.dispatch_critical_ph(state.tenant_id, state.vessel_id, state.batch_id, reading)
    end

    state = maybe_flush_downsample(state, reading)

    {:noreply,
     %{
       state
       | last_mv: reading.mv_signal,
         consecutive_high_ph: next_high_count,
         alarm_state: next_alarm
     }}
  end

  @impl true
  def handle_call({:start_batch, attrs}, _from, state) do
    with :ok <- check_lot_segregation(state, attrs) do
      case TenantStore.enqueue_batch_insert(state.tenant_id, state.vessel_id, attrs) do
        {:ok, batch_id} ->
          next_state = %{
            state
            | batch_id: batch_id,
              salinity_pct: attrs[:salinity_pct] || 0.0,
              consecutive_high_ph: 0,
              alarm_state: :nominal
          }

          {:reply, {:ok, batch_id}, next_state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  @impl true
  def handle_call({:calibrated, cal_at}, _from, state) do
    :ok = TenantStore.update_probe_calibration(state.tenant_id, state.vessel_id, cal_at)
    {:reply, :ok, %{state | probe_calibrated_at: cal_at, consecutive_high_ph: 0, alarm_state: :nominal}}
  end

  defp check_lot_segregation(state, attrs) do
    flags = Application.get_env(:brine_ledger, :features, [])

    if Keyword.get(flags, :kosher_organic_segregation, false) do
      target_cert = Map.get(attrs, :certification_status, "conventional")
      switching_up? = state.last_batch_cert == "conventional" and target_cert in ["usda_organic", "ou_kosher", "organic_kosher"]
      # TODO: pull verified CIP caustic rinse timestamp from floor tablet washdown log
      if switching_up? and not Map.get(attrs, :cip_verified, false) do
        {:error, :segregation_washdown_required}
      else
        :ok
      end
    else
      :ok
    end
  end

  defp maybe_flush_downsample(state, reading) do
    samples = [reading | state.window_samples]
    now_unix = DateTime.to_unix(reading.recorded_at)
    last_unix = if state.last_persisted_at, do: DateTime.to_unix(state.last_persisted_at), else: 0

    if now_unix - last_unix >= @downsample_window_sec do
      downsampled = average_window(samples, reading.recorded_at)
      TenantStore.enqueue_ph_write(state.tenant_id, state.vessel_id, state.batch_id, downsampled)
      %{state | last_persisted_at: reading.recorded_at, window_samples: []}
    else
      %{state | window_samples: Enum.take(samples, 20)}
    end
  end

  defp average_window(samples, ts) do
    count = length(samples)
    sum_ph = Enum.reduce(samples, 0.0, &(&1.ph_compensated + &2))
    sum_raw = Enum.reduce(samples, 0.0, &(&1.ph_raw + &2))
    sum_temp = Enum.reduce(samples, 0.0, &(&1.temp_c + &2))
    latest = hd(samples)

    %{
      recorded_at: ts,
      ph_raw: Float.round(sum_raw / count, 3),
      ph_compensated: Float.round(sum_ph / count, 3),
      temp_c: Float.round(sum_temp / count, 2),
      mv_signal: latest.mv_signal,
      ambient_rh_pct: latest.ambient_rh_pct,
      quality_flag: latest.quality_flag
    }
  end

  defp cal_age_days(nil, _now), do: 999

  defp cal_age_days(cal_at, now) do
    max(0, div(DateTime.diff(now, cal_at, :second), 86_400))
  end
end
