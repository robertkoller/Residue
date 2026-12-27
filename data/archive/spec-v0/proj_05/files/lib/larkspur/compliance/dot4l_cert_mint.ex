defmodule Larkspur.Compliance.Dot4lCertMint do
  @moduledoc false
  import Ecto.Query
  require Logger

  alias Larkspur.Repo
  alias Larkspur.Assets.Cylinder
  alias Larkspur.Compliance.{Dot4lInspection, BillingLedgerEvent}

  # $0.08 per automated DOT-4L hydrostatic or visual requalification cert
  @cert_fee_cents 8
  @hydro_interval_years 5
  @visual_interval_years 5

  def mint_certificate(inspection_id, opts \\ []) do
    Repo.transaction(fn ->
      inspection =
        Dot4lInspection
        |> preload([:cylinder, :distributor])
        |> Repo.get!(inspection_id)

      with :ok <- validate_dot4l_thresholds(inspection),
           {:ok, cert_key} <- render_and_store_pdf(inspection, opts),
           {:ok, updated_insp} <- mark_cert_minted(inspection, cert_key, opts),
           {:ok, _cyl} <- bump_cylinder_requal_due(inspection.cylinder, inspection.test_type),
           {:ok, _fee} <- record_cert_billing_event(inspection) do
        updated_insp
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp validate_dot4l_thresholds(%Dot4lInspection{passed: false}), do: {:error, :inspection_failed}

  defp validate_dot4l_thresholds(%Dot4lInspection{rin_number: rin}) when is_nil(rin) or rin == "" do
    {:error, :missing_phmsa_rin}
  end

  defp validate_dot4l_thresholds(%Dot4lInspection{test_type: "hydrostatic"} = insp) do
    min_test_psi = Float.round(insp.cylinder.service_pressure_psi * (5.0 / 3.0), 1)

    cond do
      is_nil(insp.hydro_test_pressure_psi) ->
        {:error, :missing_hydro_pressure}

      insp.hydro_test_pressure_psi < min_test_psi ->
        {:error, {:under_pressurized, insp.hydro_test_pressure_psi, min_test_psi}}

      is_nil(insp.permanent_expansion_pct) or insp.permanent_expansion_pct > 10.0 ->
        {:error, :excessive_permanent_expansion}

      true ->
        :ok
    end
  end

  defp validate_dot4l_thresholds(%Dot4lInspection{test_type: "external_visual"} = insp) do
    if is_nil(insp.tare_weight_measured_kg) do
      {:error, :missing_tare_weight}
    else
      :ok
    end
  end

  defp validate_dot4l_thresholds(_), do: {:error, :unsupported_test_type}

  defp render_and_store_pdf(inspection, opts) do
    cyl = inspection.cylinder
    dist = inspection.distributor
    part11_hash = maybe_part11_esig_hash(inspection, opts)

    # Customer-specific compliance footer for Midwest IVF & Cryo accounts
    footer_note =
      if dist.slug == "heartland_ivf_supply" do
        "49 CFR 180.211 / CAP Cryobank Traceable - RIN #{inspection.rin_number}"
      else
        "49 CFR 180.205 DOT-4L Requalification - RIN #{inspection.rin_number}"
      end

    payload = %{
      serial_number: cyl.serial_number,
      dot_spec: cyl.dot_spec,
      test_type: inspection.test_type,
      inspected_at: inspection.inspected_at,
      tare_kg: inspection.tare_weight_measured_kg,
      footer: footer_note,
      part11_esig_hash: part11_hash
    }

    cert_key = "certs/#{dist.id}/#{cyl.serial_number}/#{inspection.id}.pdf"
    # TODO(mira): swap mock PDF byte generator for ChromicPDF worker pool
    Logger.info("dot4l_cert_mint: rendered #{cert_key} payload_bytes=#{byte_size(inspect(payload))}")
    {:ok, cert_key}
  end

  # Roadmap: 21 CFR Part 11 e-signature digest for IVF embryology lab audits
  defp maybe_part11_esig_hash(inspection, opts) do
    if Application.get_env(:larkspur, :part11_esig_enabled, false) do
      signer = Keyword.get(opts, :esig_user_id, "system")
      raw = "#{inspection.id}:#{inspection.rin_number}:#{signer}:#{inspection.inspected_at}"
      :crypto.hash(:sha256, raw) |> Base.encode16(case: :lower)
    else
      nil
    end
  end

  defp mark_cert_minted(inspection, cert_key, opts) do
    attrs = %{
      cert_s3_key: cert_key,
      cert_minted_at: DateTime.utc_now() |> DateTime.truncate(:second),
      part11_sig_hash: maybe_part11_esig_hash(inspection, opts)
    }

    inspection |> Dot4lInspection.mint_changeset(attrs) |> Repo.update()
  end

  defp bump_cylinder_requal_due(%Cylinder{} = cyl, test_type) do
    years = if test_type == "hydrostatic", do: @hydro_interval_years, else: @visual_interval_years
    next_due = Date.add(Date.utc_today(), years * 365)
    cyl |> Cylinder.requal_changeset(%{next_requal_due_at: next_due}) |> Repo.update()
  end

  defp record_cert_billing_event(inspection) do
    %BillingLedgerEvent{}
    |> BillingLedgerEvent.changeset(%{
      distributor_id: inspection.distributor_id,
      event_type: "dot4l_cert_mint",
      quantity: 1,
      unit_price_cents: @cert_fee_cents,
      reference_id: inspection.id
    })
    |> Repo.insert()
  end
end
