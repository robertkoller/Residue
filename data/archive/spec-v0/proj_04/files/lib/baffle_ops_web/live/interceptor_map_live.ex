defmodule BaffleOpsWeb.InterceptorMapLive do
  use BaffleOpsWeb, :live_view

  alias BaffleOps.Compliance
  alias BaffleOps.Compliance.ProjectPlungerNov
  alias BaffleOps.Manifests.HaulerDripReconciler

  @impl true
  def mount(%{"district_id" => district_id}, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(BaffleOps.PubSub, "sonar:district:#{district_id}")
    end

    interceptors = Compliance.list_interceptors_geojson(district_id)

    {:ok,
     socket
     |> assign(:district_id, district_id)
     |> assign(:baffle_filter, "all")
     |> assign(:selected_site, nil)
     |> assign(:evasion_alerts, [])
     |> push_event("mapbox:load_interceptors", %{geojson: interceptors})}
  end

  @impl true
  def handle_event("filter_baffle", %{"condition" => condition}, socket) do
    interceptors =
      Compliance.list_interceptors_geojson(socket.assigns.district_id, baffle_condition: condition)

    {:noreply,
     socket
     |> assign(:baffle_filter, condition)
     |> push_event("mapbox:load_interceptors", %{geojson: interceptors})}
  end

  @impl true
  def handle_event("select_interceptor", %{"establishment_id" => est_id}, socket) do
    site = Compliance.get_establishment_with_tank!(est_id)
    {:noreply, assign(socket, :selected_site, site)}
  end

  @impl true
  def handle_event("issue_plunger_nov", %{"establishment_id" => est_id}, socket) do
    site = Compliance.get_establishment_with_tank!(est_id)

    case ProjectPlungerNov.enqueue_nov(site) do
      {:ok, _nov} ->
        {:noreply, put_flash(socket, :info, "NOV staged for #{site.permit_number}")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "NOV failed: #{inspect(reason)}")}
    end
  end

  @impl true
  def handle_event("audit_hauler_truck", %{"truck_id" => truck_id}, socket) do
    now = DateTime.utc_now()
    week_ago = DateTime.add(now, -7, :day)

    case HaulerDripReconciler.reconcile_truck_window(truck_id, week_ago, now) do
      {:ok, report} ->
        {:noreply, assign(socket, :evasion_alerts, [report | socket.assigns.evasion_alerts])}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Unable to reconcile truck #{truck_id}")}
    end
  end

  @impl true
  def handle_info({:sonar_frame, frame}, socket) do
    {:noreply,
     push_event(socket, "mapbox:update_manhole_sonar", %{
       manhole_id: frame.manhole_id,
       fatberg_depth_mm: frame.fatberg_depth_mm,
       interceptor_baffle_score: frame.interceptor_baffle_score
     })}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-screen bg-slate-950 text-slate-100">
      <aside class="w-96 border-r border-slate-800 p-4 overflow-y-auto space-y-4">
        <h2 class="text-lg font-semibold">FOG Interceptor &amp; Fatberg Radar</h2>
        <form phx-change="filter_baffle">
          <select name="condition" class="w-full bg-slate-900 border border-slate-700 rounded p-2">
            <option value="all" selected={@baffle_filter == "all"}>All Baffles</option>
            <option value="intact" selected={@baffle_filter == "intact"}>Intact</option>
            <option value="collapsed" selected={@baffle_filter == "collapsed"}>Collapsed</option>
            <option value="missing" selected={@baffle_filter == "missing"}>Missing</option>
          </select>
        </form>
        <%= if @selected_site do %>
          <div class="p-3 rounded bg-slate-900 border border-slate-800 space-y-2">
            <div class="font-medium"><%= @selected_site.business_name %></div>
            <div class="text-xs text-slate-400">Permit: <%= @selected_site.permit_number %></div>
            <button phx-click="issue_plunger_nov" phx-value-establishment_id={@selected_site.id} class="px-3 py-1.5 bg-amber-600 rounded text-xs font-medium">
              Stage Project Plunger NOV
            </button>
          </div>
        <% end %>
      </aside>
      <main id="fatberg-mapbox" phx-hook="MapboxFatbergLayer" phx-update="ignore" class="flex-1" />
    </div>
    """
  end
end
