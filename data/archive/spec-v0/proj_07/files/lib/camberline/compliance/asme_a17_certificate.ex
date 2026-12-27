defmodule Camberline.Compliance.AsmeA17Certificate do
  @moduledoc false
  require Logger

  @cat1_interval_days 365
  @cat5_interval_days 1825
  @elv3_chromium_enabled Application.compile_env(:camberline, :elv3_autofill, false)

  defstruct [
    :ledger_id,
    :car_id,
    :test_category,
    :tested_on,
    :next_due_on,
    :governor_tripped_fpm,
    :rated_speed_fpm,
    :safety_slide_inches,
    :witness_seal_number,
    :qei_inspector_id,
    :passed
  ]

  def build_record(attrs) do
    cat = Map.fetch!(attrs, :test_category)
    tested_on = Map.fetch!(attrs, :tested_on)
    rated_fpm = Map.fetch!(attrs, :rated_speed_fpm)
    tripped_fpm = Map.fetch!(attrs, :governor_tripped_fpm)

    within_band? = governor_within_a17_band?(rated_fpm, tripped_fpm)
    seal_ok? = valid_inspector_seal?(attrs[:witness_seal_number])

    %__MODULE__{
      ledger_id: attrs[:ledger_id],
      car_id: attrs.car_id,
      test_category: cat,
      tested_on: tested_on,
      next_due_on: next_due_date(cat, tested_on),
      governor_tripped_fpm: tripped_fpm,
      rated_speed_fpm: rated_fpm,
      safety_slide_inches: attrs[:safety_slide_inches],
      witness_seal_number: attrs[:witness_seal_number],
      qei_inspector_id: attrs[:qei_inspector_id],
      passed: within_band? and seal_ok? and Map.get(attrs, :buffer_return_ok, true)
    }
  end

  # ASME A17.1 Table 2.18.2.1 overspeed tripping bands (simplified for 100-500 FPM geared traction)
  def governor_within_a17_band?(rated_fpm, tripped_fpm) when rated_fpm > 0 and tripped_fpm > 0 do
    min_trip = rated_fpm * 1.15
    max_trip = if rated_fpm <= 150, do: rated_fpm * 1.40, else: rated_fpm * 1.25
    tripped_fpm >= min_trip and tripped_fpm <= max_trip
  end

  def governor_within_a17_band?(_, _), do: false

  def valid_inspector_seal?(seal) when is_binary(seal) do
    Regex.match?(~r/^(QEI|DOB|PA|OH)-[0-9]{4,8}$/, String.trim(seal))
  end

  def valid_inspector_seal?(_), do: false

  def compliance_status(%__MODULE__{next_due_on: due, passed: true}, today \\ Date.utc_today()) do
    days_left = Date.diff(due, today)

    cond do
      days_left < 0 -> {:overdue, abs(days_left)}
      days_left <= 30 -> {:due_soon, days_left}
      true -> {:compliant, days_left}
    end
  end

  def compliance_status(%__MODULE__{passed: false}, _today), do: {:failed_retest_required, 0}

  def export_inspector_seal_vault_payload(%__MODULE__{} = cert) do
    %{
      ledger_id: cert.ledger_id,
      car_id: cert.car_id,
      category: Atom.to_string(cert.test_category),
      seal: cert.witness_seal_number,
      qei: cert.qei_inspector_id,
      tripped_fpm: cert.governor_tripped_fpm,
      passed: cert.passed,
      due: Date.to_iso8601(cert.next_due_on)
    }
  end

  def submit_nyc_dob_elv3(%__MODULE__{} = cert) do
    if @elv3_chromium_enabled do
      # TODO: invoke headless Chromium worker via Port to fill NYC DOB NOW ELV-3 PDF fields
      {:error, :elv3_worker_not_provisioned}
    else
      Logger.debug("ELV-3 autofill disabled for car #{cert.car_id}; manual PDF export required")
      {:disabled, export_inspector_seal_vault_payload(cert)}
    end
  end

  defp next_due_date(:cat1, tested_on), do: Date.add(tested_on, @cat1_interval_days)
  defp next_due_date(:cat5, tested_on), do: Date.add(tested_on, @cat5_interval_days)
end
