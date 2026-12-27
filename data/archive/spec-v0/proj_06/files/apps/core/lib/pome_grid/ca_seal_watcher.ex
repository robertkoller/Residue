defmodule PomeGrid.CaSealWatcher do
  @moduledoc """
  Models controlled-atmosphere room seal integrity via pressure half-life decay
  and tracks cold-treatment compliance windows.
  """

  require Logger

  @ulo_varieties ["honeycrisp", "cosmic_crisp", "gala"]
  @default_min_half_life_min 10.0
  @ulo_min_half_life_min 14.0

  # USDA/WSDA Taiwan & India phytosanitary cold-treatment threshold (36.0F / 2.2C for 42 days)
  @phyto_max_temp_f 36.0
  @phyto_required_hours 1008

  defstruct [
    :room_id,
    :variety,
    :initial_pressure_pa,
    :final_pressure_pa,
    :duration_minutes,
    :half_life_minutes,
    :passed
  ]

  @doc """
  Computes pressure half-life in minutes using exponential decay:
  t_half = duration * ln(2) / ln(|P0| / |Pt|)
  """
  @spec evaluate_decay_test(map()) :: {:ok, %__MODULE__{}} | {:error, atom()}
  def evaluate_decay_test(%{initial_pressure_pa: p0, final_pressure_pa: pt, duration_minutes: dur}) 
      when dur <= 0 or p0 == 0 or pt == 0 do
    {:error, :invalid_pressure_reading}
  end

  def evaluate_decay_test(%{room_id: room_id, initial_pressure_pa: p0, final_pressure_pa: pt, duration_minutes: dur} = params) do
    ratio = abs(p0) / abs(pt)

    if ratio <= 1.0 do
      {:error, :pressure_did_not_decay}
    else
      half_life = Float.round(dur * :math.log(2) / :math.log(ratio), 2)
      variety = Map.get(params, :variety, "red_delicious") |> String.downcase()
      threshold = Map.get(params, :min_half_life_min) || threshold_for_variety(variety)
      passed = half_life >= threshold

      if not passed do
        Logger.warning("ca_seal_watcher: room=#{room_id} failed seal test (#{half_life}m < #{threshold}m)")
      end

      {:ok,
       %__MODULE__{}
       |> Map.merge(%{
         room_id: room_id,
         variety: variety,
         initial_pressure_pa: p0,
         final_pressure_pa: pt,
         duration_minutes: dur,
         half_life_minutes: half_life,
         passed: passed
       })}
    end
  end

  @doc """
  Estimates O2 ingress rate (% O2/day) from half-life and wind load differential.
  Used to warn superintendents before a room drifts above 1.8% O2.
  """
  @spec estimate_daily_o2_ingress(float(), float()) :: float()
  def estimate_daily_o2_ingress(half_life_min, ambient_wind_mph \\ 8.0) when half_life_min > 0 do
    base_leak = 1.65 / half_life_min
    wind_factor = 1.0 + max(ambient_wind_mph - 5.0, 0.0) * 0.035
    Float.round(base_leak * wind_factor, 3)
  end

  @doc """
  Feature-flagged stub for USDA/WSDA phytosanitary cold-treatment audit packets
  (Taiwan / India export containers). Returns summary metrics for now.
  """
  @spec build_phyto_audit_packet(String.t(), list(map())) :: {:ok, map()} | {:disabled, :feature_flag_off}
  def build_phyto_audit_packet(lot_id, hourly_temp_frames) do
    if Application.get_env(:pome_grid, :usda_wsda_phyto_export, false) do
      compliant_hours =
        Enum.count(hourly_temp_frames, fn frame ->
          frame.return_air_f <= @phyto_max_temp_f and frame.supply_air_f <= @phyto_max_temp_f
        end)

      # TODO(wsda-export): Wire signed PDF/CSV packet generator once WSDA Yakima office
      # finalizes the digital seal schema for 40ft reefer containers.
      {:ok,
       %{
         lot_id: lot_id,
         target_hours: @phyto_required_hours,
         compliant_hours: compliant_hours,
         ready_for_certification: compliant_hours >= @phyto_required_hours,
         max_temp_threshold_f: @phyto_max_temp_f
       }}
    else
      {:disabled, :feature_flag_off}
    end
  end

  defp threshold_for_variety(variety) when variety in @ulo_varieties, do: @ulo_min_half_life_min
  defp threshold_for_variety(_variety), do: @default_min_half_life_min
end
