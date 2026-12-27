defmodule Boleline.Analytics.SapwoodShrinkModel do
  @moduledoc false
  use GenServer
  require Logger

  @refresh_ms 24 * 60 * 60 * 1000
  @empirical_shrink %{
    "white_oak" => %{tangential_pct: 9.2, radial_pct: 4.9, hours_per_quarter: 22.0},
    "douglas_fir" => %{tangential_pct: 7.6, radial_pct: 4.8, hours_per_quarter: 14.5},
    "heart_pine" => %{tangential_pct: 7.4, radial_pct: 4.6, hours_per_quarter: 16.0},
    "american_chestnut" => %{tangential_pct: 6.7, radial_pct: 3.4, hours_per_quarter: 18.0}
  }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def predict_shrinkage(species, thickness_quarters, target_mc_pct \\ 7.5) do
    GenServer.call(__MODULE__, {:predict_shrinkage, species, thickness_quarters, target_mc_pct})
  end

  def estimate_remaining_hours(species, thickness_quarters, current_core_c) do
    GenServer.call(__MODULE__, {:estimate_hours, species, thickness_quarters, current_core_c})
  end

  def suggest_boiler_shedding(mill_cluster_ids) do
    GenServer.call(__MODULE__, {:suggest_boiler_shedding, mill_cluster_ids})
  end

  @impl true
  def init(opts) do
    parquet_dir = Keyword.get(opts, :parquet_dir, Application.app_dir(:boleline, "priv/analytics/parquet"))
    {:ok, db} = Duckdbex.open(":memory:")
    {:ok, conn} = Duckdbex.connection(db)

    state = %{db: db, conn: conn, parquet_dir: parquet_dir, views_ready: false}
    state = load_parquet_views(state)
    Process.send_after(self(), :nightly_refresh, @refresh_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:nightly_refresh, state) do
    Process.send_after(self(), :nightly_refresh, @refresh_ms)
    {:noreply, load_parquet_views(state)}
  end

  @impl true
  def handle_call({:predict_shrinkage, species, quarters, target_mc}, _from, state) do
    result =
      if state.views_ready do
        query_duckdb_shrinkage(state.conn, species, quarters, target_mc)
      else
        fallback_shrinkage(species, quarters, target_mc)
      end

    {:reply, result, state}
  end

  def handle_call({:estimate_hours, species, quarters, core_c}, _from, state) do
    base = Map.get(@empirical_shrink, species, %{hours_per_quarter: 18.0}).hours_per_quarter
    thermal_factor = max(0.35, 1.0 - max(0.0, core_c - 30.0) / 45.0)
    {:reply, {:ok, Float.round(base * quarters * thermal_factor, 1)}, state}
  end

  def handle_call({:suggest_boiler_shedding, mill_ids}, _from, state) do
    # TODO(roadmap-cogen): integrate shared wood-waste boiler steam pressure telemetry
    {:reply, {:stub, %{mills: mill_ids, recommended_shed_kw: 0}}, state}
  end

  defp load_parquet_views(%{conn: conn, parquet_dir: dir} = state) do
    flitch_glob = Path.join(dir, "flitch_outcomes/*.parquet")
    telem_glob = Path.join(dir, "kiln_telemetry/*.parquet")

    if File.exists?(Path.dirname(flitch_glob)) and Path.wildcard(flitch_glob) != [] do
      Duckdbex.query(conn, "CREATE OR REPLACE VIEW v_flitch_outcomes AS SELECT * FROM read_parquet('#{flitch_glob}')")
      Duckdbex.query(conn, "CREATE OR REPLACE VIEW v_kiln_telemetry AS SELECT * FROM read_parquet('#{telem_glob}')")
      %{state | views_ready: true}
    else
      Logger.info("sapwood_shrink_model running on empirical coefficients (no Parquet dumps in #{dir})")
      %{state | views_ready: false}
    end
  end

  defp query_duckdb_shrinkage(conn, species, quarters, target_mc) do
    sql = """
    SELECT
      AVG(radial_shrink_pct) AS avg_radial,
      AVG(tangential_shrink_pct) AS avg_tangential,
      COUNT(*) AS sample_n
    FROM v_flitch_outcomes
    WHERE species = $1
      AND thickness_quarters = $2
      AND final_mc_pct BETWEEN $3 - 1.0 AND $3 + 1.0
    """

    case Duckdbex.query(conn, sql, [species, quarters, target_mc]) do
      {:ok, res} ->
        case Duckdbex.fetch_all(res) do
          [[rad, tan, n]] when not is_nil(rad) and n >= 5 ->
            {:ok, %{source: :duckdb_parquet, radial_pct: Float.round(rad, 2), tangential_pct: Float.round(tan, 2), n: n}}

          _ ->
            fallback_shrinkage(species, quarters, target_mc)
        end

      {:error, _} ->
        fallback_shrinkage(species, quarters, target_mc)
    end
  end

  defp fallback_shrinkage(species, quarters, target_mc) do
    coeffs = Map.get(@empirical_shrink, species, %{tangential_pct: 7.5, radial_pct: 4.5})
    fsp_scale = max(0.0, (28.0 - target_mc) / 28.0)
    thickness_drag = 1.0 + (quarters - 4) * 0.02

    {:ok,
     %{
       source: :empirical,
       radial_pct: Float.round(coeffs.radial_pct * fsp_scale * thickness_drag, 2),
       tangential_pct: Float.round(coeffs.tangential_pct * fsp_scale * thickness_drag, 2),
       n: 0
     }}
  end
end