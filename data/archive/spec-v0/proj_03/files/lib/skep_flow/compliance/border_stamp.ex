defmodule SkepFlow.Compliance.BorderStamp do
  @moduledoc false
  alias SkepFlow.Repo
  alias SkepFlow.Compliance.CdfaCertificate
  alias SkepFlow.Ledger.VarroaEntry
  alias SkepFlow.Auth.QueenGate

  import Ecto.Query

  @cdfa_max_mites_per_100 2.0
  @inspection_max_age_days 21
  @ca_border_stations ~w(truckee hornbrook blythe needles winterhaven benton)

  @spec issue_movement_permit(binary(), map()) :: {:ok, CdfaCertificate.t()} | {:error, atom()}
  def issue_movement_permit(org_id, %{"yard_id" => yard_id, "border_station" => station} = params) do
    with :ok <- QueenGate.ensure_active_subscription(org_id),
         :ok <- validate_border_station(station),
         :ok <- verify_varroa_clearance(yard_id),
         :ok <- verify_afb_negative(yard_id) do
      permit_num = generate_permit_number(params["origin_state"] || "ID", station)
      expires_at = DateTime.utc_now() |> DateTime.add(14, :day)

      %CdfaCertificate{}
      |> CdfaCertificate.changeset(%{
        organization_id: org_id,
        yard_id: yard_id,
        permit_number: permit_num,
        origin_state: params["origin_state"] || "ID",
        destination_county: params["destination_county"] || "Kern",
        border_station: String.downcase(station),
        pallet_count: params["pallet_count"] || 0,
        status: "issued",
        expires_at: expires_at
      })
      |> Repo.insert()
    end
  end

  defp validate_border_station(station) do
    if String.downcase(station) in @ca_border_stations do
      :ok
    else
      {:error, :unknown_cdfa_station}
    end
  end

  defp verify_varroa_clearance(yard_id) do
    cutoff = DateTime.utc_now() |> DateTime.add(-@inspection_max_age_days, :day)

    latest_wash =
      Repo.one(
        from v in VarroaEntry,
          where: v.apiary_yard_id == ^yard_id and v.sampled_at >= ^cutoff,
          order_by: [desc: v.sampled_at],
          limit: 1
      )

    case latest_wash do
      nil ->
        {:error, :missing_recent_varroa_wash}

      %VarroaEntry{alcohol_wash_mites_per_100: rate} when rate <= @cdfa_max_mites_per_100 ->
        :ok

      %VarroaEntry{} ->
        {:error, :varroa_threshold_exceeded}
    end
  end

  defp verify_afb_negative(yard_id) do
    cutoff = DateTime.utc_now() |> DateTime.add(-@inspection_max_age_days, :day)

    count =
      Repo.aggregate(
        from(v in VarroaEntry,
          where: v.apiary_yard_id == ^yard_id and v.sampled_at >= ^cutoff and v.afb_positive == true
        ),
        :count
      )

    if count == 0, do: :ok, else: {:error, :afb_quarantine_hold}
  end

  defp generate_permit_number(origin_state, station) do
    prefix = String.upcase(String.slice(origin_state, 0, 2))
    st = String.upcase(String.slice(station, 0, 3))
    rand = :crypto.strong_rand_bytes(3) |> Base.encode16()
    "CDFA-#{prefix}-#{st}-#{rand}"
  end

  # TODO: Roadmap - export USDA NASS honey-colony loss survey + drought indemnity packet
  def export_nass_loss_packet(_org_id, _quarter) do
    {:error, :not_implemented}
  end
end
