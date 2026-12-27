defmodule BolelineWeb.GreenchainLive do
  use BolelineWeb, :live_view

  import Ecto.Query
  alias Boleline.Repo
  alias Boleline.Kiln.TramwayIngest
  alias Phoenix.PubSub

  @impl true
  def mount(params, _session, socket) do
    slug = Map.get(params, "mill", "driftless-salvage")
    mill = fetch_mill_by_slug(slug)

    if connected?(socket) and mill do
      PubSub.subscribe(Boleline.PubSub, "mill:#{mill.id}:telemetry")
      PubSub.subscribe(Boleline.PubSub, "mill:#{mill.id}:ferro")
      PubSub.subscribe(Boleline.PubSub, "mill:#{mill.id}:gateways")
    end

    {:ok,
     socket
     |> assign(:mill, mill)
     |> assign(:ephyto_preview, nil)
     |> load_mill_state()}
  end

  @impl true
  def handle_info({:telemetry_tick, frame}, socket) do
    {:noreply, assign(socket, :latest_tick, frame)}
  end

  def handle_info({:ispm15_certified, charge}, socket) do
    {:noreply, socket |> put_flash(:info, "ISPM-15 certified: #{charge.charge_code}") |> load_mill_state()}
  end

  def handle_info({:metal_alert, event}, socket) do
    scans = [event | Enum.take(socket.assigns.metal_scans, 14)]
    {:noreply, assign(socket, :metal_scans, scans)}
  end

  def handle_info({:gateway_thermal_warning, gw}, socket) do
    {:noreply, assign(socket, :thermal_alert, gw)}
  end

  @impl true
  def handle_event("certify_charge", %{"id" => charge_id}, socket) do
    case TramwayIngest.recompute_sterilization(charge_id) do
      {:ok, _ts} -> {:noreply, socket |> put_flash(:info, "Sterilization window verified.") |> load_mill_state()}
      :pending -> {:noreply, put_flash(socket, :error, "56C / 30m core hold not yet satisfied.")}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("ack_metal_hit", %{"id" => scan_id}, socket) do
    from(s in "metal_scan_events", where: s.id == type(^scan_id, Ecto.UUID))
    |> Repo.update_all(set: [acknowledged_at: DateTime.utc_now()])

    {:noreply, load_mill_state(socket)}
  end

  def handle_event("toggle_ephyto_preview", %{"code" => code}, socket) do
    preview = if socket.assigns.ephyto_preview == code, do: nil, else: code
    {:noreply, assign(socket, :ephyto_preview, preview)}
  end

  defp load_mill_state(%{assigns: %{mill: nil}} = socket) do
    assign(socket, charges: [], metal_scans: [], thermal_alert: nil, latest_tick: nil)
  end

  defp load_mill_state(%{assigns: %{mill: mill}} = socket) do
    charges =
      from(c in "kiln_charges",
        join: s in "kiln_charge_schedules", on: s.id == c.schedule_id,
        where: c.mill_id == ^mill.id and is_nil(c.closed_at),
        order_by: [desc: c.started_at],
        select: %{id: c.id, charge_code: c.charge_code, species: s.species, quarters: s.thickness_quarters, bf: c.total_board_feet, ispm15_at: c.ispm15_certified_at, ephyto: c.aphis_ephyto_status}
      )
      |> Repo.all()

    metal_scans =
      from(e in "metal_scan_events",
        where: e.mill_id == ^mill.id,
        order_by: [desc: e.scanned_at],
        limit: 15,
        select: %{id: e.id, line: e.planer_line, risk: e.risk_score, peak_mv: e.peak_amplitude_mv, hits: e.hit_count, decimated: e.decimated, acked: e.acknowledged_at, scanned_at: e.scanned_at}
      )
      |> Repo.all()

    thermal_alert =
      from(g in "kiln_gateways",
        where: g.mill_id == ^mill.id and g.status in ["throttled", "thermal_critical"],
        limit: 1,
        select: %{serial: g.nerves_serial, cpu_c: g.last_cpu_temp_c, status: g.status}
      )
      |> Repo.one()

    assign(socket, charges: charges, metal_scans: metal_scans, thermal_alert: thermal_alert, latest_tick: nil)
  end

  defp fetch_mill_by_slug(slug) do
    from(m in "mills", where: m.slug == ^slug, select: %{id: m.id, slug: m.slug, name: m.name, aphis_code: m.aphis_facility_code})
    |> Repo.one()
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-6xl p-6 space-y-6">
      <div class="flex items-center justify-between border-b pb-4">
        <div>
          <h1 class="text-2xl font-bold tracking-tight">Greenchain Live // <%= @mill && @mill.name || "Unknown Mill" %></h1>
          <p class="text-xs text-slate-500">ISPM-15 Kiln Telemetry &amp; FerroSniffer Planer Outfeed</p>
        </div>
        <div class="flex gap-2 text-xs">
          <.link navigate={~p"/greenchain?mill=driftless-salvage"} class="px-3 py-1 rounded border">Driftless Salvage</.link>
          <.link navigate={~p"/greenchain?mill=wabash-barnwood"} class="px-3 py-1 rounded border">Wabash Barnwood</.link>
        </div>
      </div>

      <%= if @thermal_alert do %>
        <div class="rounded border border-amber-400 bg-amber-50 p-3 text-sm text-amber-900">
          CM4 Gateway <strong><%= @thermal_alert.serial %></strong> <%= @thermal_alert.status %> (<%= Float.round(@thermal_alert.cpu_c || 0.0, 1) %>C) - check enclosure sawdust filter.
        </div>
      <% end %>

      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <section class="border rounded p-4 space-y-3">
          <h2 class="font-semibold text-sm uppercase tracking-wider text-slate-600">Active Kiln Charges</h2>
          <div :for={c <- @charges} class="flex items-center justify-between border-t pt-2 text-sm">
            <div>
              <div class="font-mono font-semibold"><%= c.charge_code %> (<%= c.species %> <%= c.quarters %>/4)</div>
              <div class="text-xs text-slate-500"><%= c.bf %> bf - <%= if c.ispm15_at, do: "ISPM-15 OK", else: "Heating" %></div>
            </div>
            <div class="flex gap-2">
              <button phx-click="certify_charge" phx-value-id={c.id} class="px-2 py-1 text-xs rounded bg-emerald-700 text-white">Verify 56C</button>
              <button phx-click="toggle_ephyto_preview" phx-value-code={c.charge_code} class="px-2 py-1 text-xs rounded border">ePhyto (<%= c.ephyto %>)</button>
            </div>
          </div>
        </section>

        <section class="border rounded p-4 space-y-3">
          <h2 class="font-semibold text-sm uppercase tracking-wider text-slate-600">FerroSniffer Planer Scans</h2>
          <div :for={s <- @metal_scans} class="flex items-center justify-between border-t pt-2 text-sm">
            <div>
              <span class="font-mono">Line <%= s.line %></span> - Risk <strong><%= Float.round(s.risk, 1) %></strong> (<%= Float.round(s.peak_mv, 1) %> mV, <%= s.hits %> hits)
              <span :if={s.decimated} class="ml-1 text-xs text-amber-700">[2x burst]</span>
            </div>
            <button :if={is_nil(s.acked)} phx-click="ack_metal_hit" phx-value-id={s.id} class="px-2 py-1 text-xs rounded bg-rose-700 text-white">Pull Flitch</button>
          </div>
        </section>
      </div>
    </div>
    """
  end
end