defmodule Boleline.Billing.TallyLedger do
  @moduledoc false
  import Ecto.Query
  require Logger

  alias Boleline.Repo
  alias Ecto.Multi

  @default_rate_cents 4
  @gateway_lease_cents 38_000
  @replay_grace_hours 72

  def calculate_board_feet(thickness_quarters, width_in, length_ft) do
    thickness_in = thickness_quarters / 4.0
    Float.round(thickness_in * width_in * length_ft / 12.0, 2)
  end

  def record_kiln_certification(charge) do
    mill = get_mill!(charge.mill_id)
    bf = Decimal.to_float(charge.total_board_feet || Decimal.new(0))
    certified_at = charge.ispm15_certified_at || DateTime.utc_now()

    rate_cents = effective_rate_cents(mill, "kiln_certification", charge.id, certified_at)
    amount_cents = round(bf * rate_cents)
    idem_key = "kiln_cert:#{charge.gateway_id}:#{charge.id}"

    insert_idempotent_event(%{
      mill_id: mill.id,
      charge_id: charge.id,
      flitch_id: nil,
      gateway_id: charge.gateway_id,
      event_type: "kiln_certification",
      idempotency_key: idem_key,
      board_feet: bf,
      unit_rate_cents: rate_cents,
      amount_cents: amount_cents,
      source_seq_at: certified_at
    })
  end

  def record_metal_scan(flitch, gateway_id, frame_seq, scanned_at) do
    mill = get_mill!(flitch.mill_id)
    bf = Decimal.to_float(flitch.board_feet)
    rate_cents = effective_rate_cents(mill, "metal_scan", flitch.charge_id, scanned_at)
    amount_cents = round(bf * rate_cents)

    # Deterministic key prevents duplicate billing when rural LTE blackouts replay SQLite buffers.
    idem_key = "metal_scan:#{gateway_id}:#{flitch.id}:#{frame_seq}"

    insert_idempotent_event(%{
      mill_id: mill.id,
      charge_id: flitch.charge_id,
      flitch_id: flitch.id,
      gateway_id: gateway_id,
      event_type: "metal_scan",
      idempotency_key: idem_key,
      board_feet: bf,
      unit_rate_cents: rate_cents,
      amount_cents: amount_cents,
      source_seq_at: scanned_at
    })
  end

  def monthly_statement(mill_id, %Date{year: y, month: m}) do
    start_dt = DateTime.new!(Date.new!(y, m, 1), ~T[00:00:00], "Etc/UTC")
    end_dt = DateTime.add(start_dt, Date.days_in_month(start_dt) * 86_400, :second)

    mill = get_mill!(mill_id)
    active_gateways =
      from(g in "kiln_gateways", where: g.mill_id == ^mill_id and g.status != "decommissioned", select: count(g.id))
      |> Repo.one()

    usage =
      from(e in "tally_ledger_events",
        where: e.mill_id == ^mill_id and e.source_seq_at >= ^start_dt and e.source_seq_at < ^end_dt,
        select: %{
          total_bf: coalesce(sum(e.board_feet), 0),
          usage_cents: coalesce(sum(e.amount_cents), 0),
          replay_count: filter(count(e.id), e.late_replay == true)
        }
      )
      |> Repo.one()

    lease_cents = (active_gateways || 0) * (mill.gateway_lease_cents || @gateway_lease_cents)

    %{
      mill_slug: mill.slug,
      period: "#{y}-#{String.pad_leading(Integer.to_string(m), 2, "0")}",
      active_gateways: active_gateways || 0,
      lease_cents: lease_cents,
      certified_board_feet: Decimal.to_float(usage.total_bf),
      usage_cents: usage.usage_cents,
      total_due_cents: lease_cents + usage.usage_cents,
      late_replays_reconciled: usage.replay_count
    }
  end

  defp insert_idempotent_event(attrs) do
    now = DateTime.utc_now()
    age_hours = DateTime.diff(now, attrs.source_seq_at, :second) / 3600.0
    late_replay = age_hours > 1.0 and age_hours <= @replay_grace_hours

    row =
      attrs
      |> Map.put(:late_replay, late_replay)
      |> Map.put(:recorded_at, now)

    Multi.new()
    |> Multi.insert_all(:ledger, "tally_ledger_events", [row],
      on_conflict: :nothing,
      conflict_target: [:idempotency_key],
      returning: [:id]
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{ledger: {1, [inserted]}}} ->
        {:ok, inserted.id}

      {:ok, %{ledger: {0, []}}} ->
        Logger.debug("tally_ledger deduplicated replay key=#{attrs.idempotency_key}")
        {:ok, :deduplicated}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp effective_rate_cents(%{slug: "wabash-barnwood", id: mill_id}, "kiln_certification", charge_id, _at) when not is_nil(charge_id) do
    already_scanned? =
      from(e in "tally_ledger_events",
        where: e.mill_id == ^mill_id and e.charge_id == ^charge_id and e.event_type == "metal_scan",
        limit: 1,
        select: 1
      )
      |> Repo.one()

    if already_scanned?, do: 0, else: @default_rate_cents
  end

  defp effective_rate_cents(%{slug: "driftless-salvage", id: mill_id}, _type, _charge_id, at) do
    month_start = %{at | day: 1, hour: 0, minute: 0, second: 0, microsecond: {0, 0}}
    mtd_bf =
      from(e in "tally_ledger_events",
        where: e.mill_id == ^mill_id and e.source_seq_at >= ^month_start,
        select: coalesce(sum(e.board_feet), 0)
      )
      |> Repo.one()
      |> Decimal.to_float()

    if mtd_bf >= 50_000.0, do: 3, else: @default_rate_cents
  end

  defp effective_rate_cents(mill, _type, _charge_id, _at), do: mill.per_bf_rate_cents || @default_rate_cents

  defp get_mill!(mill_id) do
    from(m in "mills",
      where: m.id == ^mill_id,
      select: %{id: m.id, slug: m.slug, per_bf_rate_cents: m.per_bf_rate_cents, gateway_lease_cents: m.gateway_lease_cents}
    )
    |> Repo.one!()
  end
end