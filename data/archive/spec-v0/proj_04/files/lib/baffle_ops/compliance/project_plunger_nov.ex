defmodule BaffleOps.Compliance.ProjectPlungerNov do
  @moduledoc false

  import Ecto.Query
  require Logger

  alias BaffleOps.Repo
  alias BaffleOps.Compliance.{FoodServiceEstablishment, NoticeOfViolation}
  alias BaffleOps.Manifests.GreaseManifestLedger

  @pump_window_days 90
  @max_missed_windows 2
  @lob_letters_url "https://api.lob.com/v1/letters"

  def scan_and_enqueue_delinquents(district_id, as_of \\ DateTime.utc_now()) do
    cutoff = DateTime.add(as_of, -(@pump_window_days * @max_missed_windows), :day)

    delinquents =
      from(fse in FoodServiceEstablishment,
        left_join: m in GreaseManifestLedger,
        on: m.establishment_id == fse.id and m.event_type == "pump_out" and m.pumped_at >= ^cutoff,
        where: fse.district_id == ^district_id and fse.permit_status == "active" and is_nil(m.id)
      )
      |> Repo.all()

    Enum.map(delinquents, &enqueue_nov(&1, as_of))
  end

  def enqueue_nov(%FoodServiceEstablishment{} = fse, issued_at \\ DateTime.utc_now()) do
    attrs = %{
      establishment_id: fse.id,
      district_id: fse.district_id,
      violation_code: "FOG-90D-X2",
      issued_at: issued_at,
      status: "pending_dispatch"
    }

    with {:ok, nov} <- %NoticeOfViolation{} |> NoticeOfViolation.changeset(attrs) |> Repo.insert() do
      if project_plunger_enabled?(fse.district_id) do
        dispatch_lob_certified_mail(nov, fse)
      else
        Logger.info("Project Plunger dry-run: NOV #{nov.id} staged for #{fse.permit_number}")
        {:ok, nov}
      end
    end
  end

  defp dispatch_lob_certified_mail(nov, fse) do
    pdf_url = render_nov_pdf_stub(nov, fse)

    body = %{
      description: "EPA Pretreatment NOV #{fse.permit_number}",
      to: %{
        name: fse.business_name,
        address_line1: fse.street_address,
        address_city: fse.city,
        address_state: fse.state,
        address_zip: fse.zip_code
      },
      from: Application.fetch_env!(:baffle_ops, :municipal_return_address_id),
      file: pdf_url,
      color: false,
      extra_service: "certified"
    }

    api_key = Application.fetch_env!(:baffle_ops, :lob_api_key)

    case Req.post(@lob_letters_url, json: body, auth: {:basic, "#{api_key}:"}) do
      {:ok, %{status: 200, body: %{"id" => lob_id}}} ->
        nov
        |> NoticeOfViolation.changeset(%{status: "dispatched", lob_letter_id: lob_id})
        |> Repo.update()

      {:ok, %{status: status, body: err}} ->
        Logger.error("Lob certified mail failed (#{status}): #{inspect(err)}")
        {:error, :lob_dispatch_failed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def handle_lob_webhook(%{"event_type" => %{"id" => "letter.certified.delivered"}, "body" => body}) do
    # TODO(project-plunger): persist USPS return-receipt tracking_number on NoticeOfViolation
    Logger.info("Lob certified delivery confirmed for #{body["id"]}")
    :ok
  end

  defp project_plunger_enabled?(_district_id) do
    Application.get_env(:baffle_ops, :feature_flags, [])[:project_plunger_lob_dispatch] == true
  end

  defp render_nov_pdf_stub(nov, _fse) do
    "https://storage.baffleops.internal/nov/#{nov.id}.pdf"
  end
end
