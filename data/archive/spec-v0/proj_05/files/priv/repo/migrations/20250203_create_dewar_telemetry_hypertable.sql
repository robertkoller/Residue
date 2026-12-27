-- TimescaleDB hypertable for LoRaWAN / BLE neck-collar boil-off telemetry

CREATE EXTENSION IF NOT EXISTS timescaledb;

CREATE TABLE IF NOT EXISTS dewar_telemetry_frames (
    collar_mac MACADDR NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL,
    distributor_id UUID NOT NULL,
    tare_weight_kg NUMERIC(7, 3) NOT NULL,
    headspace_kpa INTEGER NOT NULL,
    rssi_dbm SMALLINT,
    battery_mv SMALLINT,
    prv_venting BOOLEAN NOT NULL DEFAULT FALSE,
    frost_alarm BOOLEAN NOT NULL DEFAULT FALSE,
    ingested_via TEXT NOT NULL DEFAULT 'lorawan_gateway',
    PRIMARY KEY (collar_mac, recorded_at)
);

SELECT create_hypertable(
    'dewar_telemetry_frames',
    'recorded_at',
    chunk_time_interval => INTERVAL '7 days',
    if_not_exists => TRUE
);

ALTER TABLE dewar_telemetry_frames SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'collar_mac',
    timescaledb.compress_orderby = 'recorded_at DESC'
);

SELECT add_compression_policy('dewar_telemetry_frames', INTERVAL '14 days', if_not_exists => TRUE);

-- Workaround for Monday 06:00-09:00 bulk-route sync lockups when 300+ trucks upload
-- 72h of cached weekend SQLite frames simultaneously: keep continuous aggregate
-- materialized_only = true and trigger refreshes via staggered Oban jobs.
CREATE MATERIALIZED VIEW IF NOT EXISTS dewar_hourly_boiloff
WITH (timescaledb.continuous, timescaledb.materialized_only = true) AS
SELECT
    collar_mac,
    time_bucket(INTERVAL '1 hour', recorded_at) AS bucket,
    FIRST(tare_weight_kg, recorded_at) AS start_weight_kg,
    LAST(tare_weight_kg, recorded_at) AS end_weight_kg,
    AVG(headspace_kpa) AS avg_headspace_kpa,
    AVG(rssi_dbm) AS avg_rssi_dbm,
    COUNT(*) AS frame_count,
    BOOL_OR(prv_venting) AS had_prv_vent
FROM dewar_telemetry_frames
GROUP BY collar_mac, time_bucket(INTERVAL '1 hour', recorded_at)
WITH NO DATA;
