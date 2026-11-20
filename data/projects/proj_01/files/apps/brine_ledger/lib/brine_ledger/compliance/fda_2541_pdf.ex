defmodule BrineLedger.Compliance.Fda2541Pdf do
  @moduledoc false
  require Logger

  alias BrineLedger.Analytics.DuckRunner
  alias BrineLedger.TenantStore

  @fda_max_equilibrium_ph 4.60
  @kahm_rh_threshold 78.0
  @typst_template "priv/compliance/fda_2541e_dossier.typ"

  def generate_batch_dossier(tenant_id, batch_id, opts \\ []) do
    batch = TenantStore.get_batch!(tenant_id, batch_id)
    genealogy = TenantStore.list_lot_genealogy(tenant_id, batch_id)
    db_path = TenantStore.sqlite_path(tenant_id)

    metrics = DuckRunner.summarize_batch_ph(db_path, batch_id)
    kahm_risk = evaluate_kahm_yeast_risk(db_path, batch_id)

    if metrics.equilibrium_ph > @fda_max_equilibrium_ph do
      {:error, {:equilibrium_ph_exceeded, metrics.equilibrium_ph}}
    else
      payload = %{
        tenant_id: tenant_id,
        batch_code: batch.batch_code,
        product_line: batch.product_line,
        sid_number: Keyword.get(opts, :sid_number, "PENDING-2541E"),
        scheduled_process_code: Keyword.get(opts, :process_code, "21CFR114-ACID"),
        process_authority: Keyword.get(opts, :process_authority, "Midwest Acidified Food Lab"),
        equilibrium_ph: metrics.equilibrium_ph,
        max_observed_ph: metrics.max_ph,
        hold_hours: metrics.hours_below_4_6,
        min_temp_c: metrics.min_temp_c,
        kahm_spoilage_advisory: kahm_risk,
        raw_lots: genealogy,
        sqlite_archive_sha256: file_sha256(db_path),
        generated_at: DateTime.utc_now() |> DateTime.to_iso8601()
      }

      with {:ok, pdf_path} <- render_typst_pdf(tenant_id, batch.batch_code, payload) do
        pdf_hash = file_sha256(pdf_path)

        TenantStore.record_fda_filing(tenant_id, %{
          batch_id: batch_id,
          sid_number: payload.sid_number,
          process_authority_name: payload.process_authority,
          scheduled_process_code: payload.scheduled_process_code,
          equilibrium_ph: metrics.equilibrium_ph,
          hold_hours: metrics.hours_below_4_6,
          pdf_sha256: pdf_hash,
          generated_at: DateTime.utc_now()
        })

        {:ok, %{pdf_path: pdf_path, sha256: pdf_hash, metrics: metrics}}
      end
    end
  end

  defp evaluate_kahm_yeast_risk(db_path, batch_id) do
    # Non-climate-controlled warehouses in Midwest/PNW summers see ambient RH spikes
    # that precede surface kahm yeast pellicles on open-head oak barrels.
    flags = Application.get_env(:brine_ledger, :features, [])

    if Keyword.get(flags, :kahm_yeast_predictor, false) do
      spikes = DuckRunner.count_humidity_spikes(db_path, batch_id, @kahm_rh_threshold)
      if spikes >= 12, do: :elevated_rh_watch, else: :low
    else
      :not_evaluated
    end
  end

  defp render_typst_pdf(tenant_id, batch_code, payload) do
    out_dir = Path.join([System.tmp_dir!(), "crockline_2541", tenant_id])
    File.mkdir_p!(out_dir)
    json_path = Path.join(out_dir, "#{batch_code}.json")
    pdf_path = Path.join(out_dir, "fda_2541_#{batch_code}.pdf")

    File.write!(json_path, Jason.encode!(payload))
    template_abs = Application.app_dir(:brine_ledger, @typst_template)

    case System.cmd("typst", ["compile", "--input", "data=#{json_path}", template_abs, pdf_path],
           stderr_to_stdout: true
         ) do
      {_out, 0} ->
        {:ok, pdf_path}

      {err, code} ->
        Logger.error("Typst 2541 PDF compile failed (#{code}): #{err}")
        {:error, :pdf_render_failed}
    end
  end

  defp file_sha256(path) do
    File.stream!(path, [], 65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
