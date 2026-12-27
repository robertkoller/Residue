defmodule Camberline.Entrapment.EntrapmentTriageFSM do
  @moduledoc false
  require Logger

  @after_hours_bridge_fee_cents 150
  @ack_timeout_ms :timer.minutes(6)
  @default_tz "America/New_York"

  @type state :: :ringing | :triaging | :dispatched | :en_route | :on_site | :cleared | :escalated_911

  defstruct [
    :dispatch_id,
    :tenant_id,
    :car_id,
    :building_id,
    :caller_phone,
    :mechanic_id,
    :hoistway_snr_db,
    :state,
    :opened_at,
    :acknowledged_at,
    :cleared_at,
    :bridge_surcharge_cents,
    :notes,
    :escalation_timer_ref
  ]

  def new(attrs) do
    opened_at = Map.get(attrs, :opened_at, DateTime.utc_now())
    tz = Map.get(attrs, :timezone, @default_tz)

    %__MODULE__{
      dispatch_id: attrs.dispatch_id,
      tenant_id: attrs.tenant_id,
      car_id: attrs.car_id,
      building_id: attrs.building_id,
      caller_phone: attrs.caller_phone,
      hoistway_snr_db: Map.get(attrs, :hoistway_snr_db),
      state: :ringing,
      opened_at: opened_at,
      bridge_surcharge_cents: compute_bridge_fee(opened_at, tz),
      notes: []
    }
  end

  def transition(%__MODULE__{state: :ringing} = fsm, {:answer_bridge, %{car_stalled: true} = ctx}) do
    # Check hoistway_snr_beacon health; low SNR in concrete shafts often means pit node is submerged or dead
    snr_warning =
      case ctx[:hoistway_snr_db] do
        snr when is_number(snr) and snr < -11.5 -> ["weak hoistway_snr_beacon (#{snr} dB)"]
        _ -> []
      end

    {:ok, %{fsm | state: :triaging, hoistway_snr_db: ctx[:hoistway_snr_db], notes: fsm.notes ++ snr_warning}}
  end

  def transition(%__MODULE__{state: :ringing} = fsm, {:answer_bridge, %{car_stalled: false}}) do
    {:ok, %{fsm | state: :cleared, cleared_at: DateTime.utc_now(), notes: fsm.notes ++ ["nuisance_cab_phone_press"]}}
  end

  def transition(%__MODULE__{state: :triaging} = fsm, {:page_mechanic, mechanic_id, timer_pid}) do
    ref = Process.send_after(timer_pid, {:entrapment_ack_timeout, fsm.dispatch_id}, @ack_timeout_ms)
    {:ok, %{fsm | state: :dispatched, mechanic_id: mechanic_id, escalation_timer_ref: ref}}
  end

  def transition(%__MODULE__{state: :dispatched} = fsm, {:mechanic_ack, mechanic_id}) do
    if fsm.escalation_timer_ref, do: Process.cancel_timer(fsm.escalation_timer_ref)

    {:ok,
     %{
       fsm
       | state: :en_route,
         mechanic_id: mechanic_id,
         acknowledged_at: DateTime.utc_now(),
         escalation_timer_ref: nil
     }}
  end

  def transition(%__MODULE__{state: :dispatched} = fsm, :ack_timeout) do
    Logger.warning("Entrapment #{fsm.dispatch_id} unacknowledged after 6m; escalating to municipal 911")
    {:ok, %{fsm | state: :escalated_911, escalation_timer_ref: nil}}
  end

  def transition(%__MODULE__{state: :en_route} = fsm, :arrived_machine_room) do
    {:ok, %{fsm | state: :on_site}}
  end

  def transition(%__MODULE__{state: :on_site} = fsm, {:release_passengers, handoff_opts}) do
    notes = maybe_extract_relay_parts(handoff_opts, fsm.notes)
    {:ok, %{fsm | state: :cleared, cleared_at: DateTime.utc_now(), notes: notes}}
  end

  def transition(%__MODULE__{state: state}, event) do
    {:error, {:invalid_transition, state, event}}
  end

  defp compute_bridge_fee(utc_dt, tz) do
    case DateTime.shift_zone(utc_dt, tz) do
      {:ok, local_dt} ->
        dow = Date.day_of_week(local_dt)
        after_hours? = local_dt.hour >= 18 or local_dt.hour < 6 or dow in [6, 7]
        if after_hours?, do: @after_hours_bridge_fee_cents, else: 0

      _ ->
        @after_hours_bridge_fee_cents
    end
  end

  # Roadmap: mechanic shift-handoff voice transcription for obsolete Otis 211/311 relays
  defp maybe_extract_relay_parts(%{voice_transcript: text}, notes) when is_binary(text) do
    if Application.get_env(:camberline, :voice_handoff_transcription, false) do
      # TODO(camberline-412): wire Whisper-tiny ONNX extractor for Otis 211/311 contactors
      matches = Regex.scan(~r/\b(211|311)-[A-Z0-9]{2,5}\b/, text) |> Enum.map(&hd/1)
      notes ++ ["extracted_parts:" <> Enum.join(matches, ",")]
    else
      notes
    end
  end

  defp maybe_extract_relay_parts(_, notes), do: notes
end
