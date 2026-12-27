defmodule Larkspur.Dispatch.MilkrunVentLoss do
  @moduledoc false
  import Ecto.Query
  require Logger

  alias Larkspur.Repo
  alias Larkspur.Dispatch.{CustodyHop, MilkrunStop, VentLossTariff}
  alias Larkspur.Assets.Cylinder

  @default_hose_cooldown_kg 0.85
  @default_ambient_temp_f 72.0

  @doc """
  Reconciles offline SQLite route delta payloads uploaded from ruggedized
  Android tablets at depot Wi-Fi and computes LN2 milkrun vent loss.
  """
  def reconcile_route_delta(distributor_id, stop_id, hops_payload) when is_list(hops_payload) do
    stop = Repo.get_by!(MilkrunStop, id: stop_id, distributor_id: distributor_id)
    tariff = fetch_active_tariff(distributor_id, stop.region_code)

    results =
      Enum.map(hops_payload, fn raw_hop ->
        ingest_custody_hop(distributor_id, stop, raw_hop)
      end)

    vent_summary = compute_stop_vent_loss(stop, tariff, results)

    if Application.get_env(:larkspur, :ff_edi856_asn_sync, false) do
      maybe_emit_edi856_delta(stop, vent_summary)
    end

    {:ok, %{ingested: length(results), vent_loss_kg: vent_summary.total_vent_loss_kg}}
  end

  defp ingest_custody_hop(distributor_id, stop, raw_hop) do
    sqlite_uuid = Map.fetch!(raw_hop, "truck_sqlite_uuid")

    case Repo.get_by(CustodyHop, truck_sqlite_uuid: sqlite_uuid) do
      %CustodyHop{} = existing ->
        {:ok, existing}

      nil ->
        resolve_and_insert_hop(distributor_id, stop, raw_hop)
    end
  end

  defp resolve_and_insert_hop(distributor_id, stop, raw_hop) do
    scanned_serial = Map.get(raw_hop, "barcode_serial")
    sharpie_lot = Map.get(raw_hop, "sharpie_lot_fallback")

    # Drivers frequently bypass frost-crusted barcode labels with handwritten Sharpie
    # lot numbers on DOT-4L necks. Accept the hop into a reconciliation queue instead
    # of blocking the entire depot Wi-Fi route sync.
    {cylinder_id, hop_type, needs_reconcile} =
      case find_cylinder_by_serial(distributor_id, scanned_serial) do
        %Cylinder{id: id} ->
          {id, Map.fetch!(raw_hop, "hop_type"), false}

        nil when is_binary(sharpie_lot) and sharpie_lot != "" ->
          Logger.warning("milkrun_vent_loss: frost barcode bypass sharpie_lot=#{sharpie_lot}")
          {nil, "sharpie_override", true}

        nil ->
          {nil, Map.fetch!(raw_hop, "hop_type"), true}
      end

    attrs = %{
      distributor_id: distributor_id,
      cylinder_id: cylinder_id,
      milkrun_stop_id: stop.id,
      hop_type: hop_type,
      truck_sqlite_uuid: Map.fetch!(raw_hop, "truck_sqlite_uuid"),
      driver_id: Map.get(raw_hop, "driver_id"),
      sharpie_lot_fallback: sharpie_lot,
      barcode_unreadable_reason: Map.get(raw_hop, "barcode_unreadable_reason"),
      needs_manual_reconcile: needs_reconcile,
      gross_weight_kg: Map.get(raw_hop, "gross_weight_kg"),
      recorded_at: parse_iso8601(Map.fetch!(raw_hop, "recorded_at"))
    }

    %CustodyHop{} |> CustodyHop.changeset(attrs) |> Repo.insert()
  end

  defp find_cylinder_by_serial(_dist_id, nil), do: nil
  defp find_cylinder_by_serial(_dist_id, ""), do: nil

  defp find_cylinder_by_serial(distributor_id, serial) do
    Repo.get_by(Cylinder, distributor_id: distributor_id, serial_number: String.trim(serial))
  end

  defp compute_stop_vent_loss(stop, tariff, hop_results) do
    drops =
      Enum.count(hop_results, fn
        {:ok, %CustodyHop{hop_type: t}} -> t in ["clinic_drop", "sharpie_override"]
        _ -> false
      end)

    ambient_f = stop.ambient_temp_f || @default_ambient_temp_f
    temp_factor = 1.0 + max(ambient_f - 70.0, 0.0) * (tariff.ambient_slope_per_f || 0.008)
    hose_loss = (tariff.hose_cooldown_kg || @default_hose_cooldown_kg) * temp_factor
    prv_blowdown = drops * (tariff.prv_blowdown_kg_per_drop || 0.22)

    %{total_vent_loss_kg: Float.round(hose_loss + prv_blowdown, 3), drop_count: drops}
  end

  defp fetch_active_tariff(distributor_id, region_code) do
    query =
      from t in VentLossTariff,
        where: t.distributor_id == ^distributor_id and t.region_code == ^region_code,
        limit: 1

    Repo.one(query) || %VentLossTariff{hose_cooldown_kg: @default_hose_cooldown_kg, ambient_slope_per_f: 0.008}
  end

  # Roadmap: Direct EDI-856 Advance Ship Notice reconciliation with Airgas & Praxair depots
  defp maybe_emit_edi856_delta(stop, vent_summary) do
    # TODO(dan): map stop.bulk_trailer_bol into X12 856 segment before Q3 Praxair Midwest pilot
    Logger.debug("edi856_stub: stop=#{stop.id} vent_kg=#{vent_summary.total_vent_loss_kg}")
    :ok
  end

  defp parse_iso8601(ts) do
    {:ok, dt, _} = DateTime.from_iso8601(ts)
    dt
  end
end
