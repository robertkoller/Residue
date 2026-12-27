defmodule SkepFlow.Sync.WaggleSync do
  @moduledoc false
  require Logger

  alias SkepFlow.Repo
  alias SkepFlow.Sync.{WalDecoder, SyncCheckpoint}
  alias SkepFlow.Grading.ColonyInspection

  import Ecto.Query

  @max_wal_frame_bytes 8_388_608
  @weigh_hive_ble_enabled Application.compile_env(:skep_flow, :weigh_hive_ble_stream, false)

  @type sync_result :: {:ok, %{applied: non_neg_integer(), conflicts: non_neg_integer()}} | {:error, atom()}

  @spec ingest_wal_delta(binary(), map()) :: sync_result()
  def ingest_wal_delta(compressed_wal, %{"tablet_id" => tablet_id, "org_id" => org_id} = meta) do
    with :ok <- SkepFlow.Auth.QueenGate.verify_sync_token(org_id, meta["sync_token"]),
         {:ok, raw_wal} <- decompress_zstd_frame(compressed_wal),
         {:ok, ops} <- WalDecoder.decode_sqlite_wal(raw_wal) do
      Repo.transaction(fn ->
        {applied, conflicts} =
          Enum.reduce(ops, {0, 0}, fn op, {app_acc, conf_acc} ->
            case apply_field_op(op, tablet_id, meta["crew_role"] || "helper") do
              {:ok, :applied} -> {app_acc + 1, conf_acc}
              {:ok, :conflict_resolved} -> {app_acc + 1, conf_acc + 1}
              {:skip, _reason} -> {app_acc, conf_acc}
            end
          end)

        record_checkpoint!(tablet_id, meta["wal_seq"], :crypto.hash(:sha256, raw_wal), conflicts)

        if @weigh_hive_ble_enabled and is_list(meta["weigh_hive_deltas"]) do
          ingest_weigh_hive_deltas(meta["weigh_hive_deltas"], org_id)
        end

        %{applied: applied, conflicts: conflicts}
      end)
    end
  end

  defp decompress_zstd_frame(payload) when byte_size(payload) > @max_wal_frame_bytes do
    {:error, :wal_frame_too_large}
  end

  defp decompress_zstd_frame(payload) do
    case :ezstd.decompress(payload) do
      {:error, _reason} -> {:error, :corrupt_zstd_wal}
      raw when is_binary(raw) -> {:ok, raw}
    end
  end

  # Workaround for rural dead-zone split-brain: two crew tablets inspect the same
  # 4-hive pallet offline in Almond orchards before regaining LTE.
  defp apply_field_op(%{table: "colony_inspections", row: row}, tablet_id, crew_role) do
    existing =
      Repo.one(
        from c in ColonyInspection,
          where: c.pallet_load_id == ^row["pallet_load_id"],
          order_by: [desc: c.inspected_at],
          limit: 1
      )

    case existing do
      nil ->
        insert_inspection(row, tablet_id, crew_role)
        {:ok, :applied}

      %ColonyInspection{} = current ->
        case resolve_pallet_conflict(current, row, crew_role) do
          :accept_incoming ->
            insert_inspection(row, tablet_id, crew_role)
            Logger.warning("waggle_sync conflict resolved in favor of #{tablet_id} on pallet #{row["pallet_load_id"]}")
            {:ok, :conflict_resolved}

          :keep_existing ->
            {:skip, :stale_offline_edit}
        end
    end
  end

  defp apply_field_op(%{table: "pallet_loads", row: row}, _tablet_id, _crew_role) do
    Repo.query!(
      "UPDATE pallet_loads SET current_yard_id = $1, updated_at = NOW() WHERE rfid_tag_id = $2",
      [row["current_yard_id"], row["rfid_tag_id"]]
    )

    {:ok, :applied}
  end

  defp apply_field_op(_unknown_op, _tablet_id, _crew_role), do: {:skip, :unsupported_table}

  defp resolve_pallet_conflict(current, incoming, incoming_role) do
    {:ok, incoming_ts, _} = DateTime.from_iso8601(incoming["inspected_at"])
    diff_sec = DateTime.diff(incoming_ts, current.inspected_at, :second)

    cond do
      abs(diff_sec) <= 1800 and incoming_role == "lead_grader" and current.crew_role != "lead_grader" ->
        :accept_incoming

      diff_sec > 0 ->
        :accept_incoming

      true ->
        :keep_existing
    end
  end

  defp insert_inspection(row, tablet_id, crew_role) do
    %ColonyInspection{}
    |> ColonyInspection.changeset(Map.merge(row, %{"source_tablet_id" => tablet_id, "crew_role" => crew_role}))
    |> Repo.insert!()
  end

  defp record_checkpoint!(tablet_id, wal_seq, sha256, conflicts) do
    %SyncCheckpoint{}
    |> SyncCheckpoint.changeset(%{
      tablet_id: tablet_id,
      last_wal_seq: wal_seq,
      payload_sha256: Base.encode16(sha256, case: :lower),
      conflict_count: conflicts,
      synced_at: DateTime.utc_now()
    })
    |> Repo.insert!(on_conflict: :replace_all, conflict_target: :tablet_id)
  end

  # TODO: Roadmap Q4 - stream BLE load-cell nectar-flow deltas from WeighHive scales
  defp ingest_weigh_hive_deltas(deltas, org_id) do
    Logger.debug("WeighHive BLE stub received #{length(deltas)} scale frames for org #{org_id}")
    :ok
  end
end
