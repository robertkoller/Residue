use std::collections::HashMap;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tokio::fs::{File, OpenOptions};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;
use tokio::time;

use crate::lora_decoder::DecodedFrame;

const BUCKET_WINDOW: Duration = Duration::from_secs(300);
const HEARTBEAT_INTERVAL: Duration = Duration::from_secs(600);
const FDA_CRITICAL_PH: f32 = 4.60;
const MAX_SPOOL_LINES: usize = 50_000;

#[derive(Debug, Clone)]
pub struct BridgeConfig {
    pub gateway_eui: String,
    pub tenant_id: String,
    pub ingest_url: String,
    pub gateway_token: String,
    pub spool_path: PathBuf,
}

#[derive(Debug, Serialize, Deserialize)]
struct UpstreamBatch {
    gateway_eui: String,
    tenant_id: String,
    urgent: bool,
    readings: Vec<DecodedFrame>,
}

struct VesselBucket {
    first_seen: Instant,
    samples: Vec<DecodedFrame>,
}

pub async fn run_puck_bridge(
    cfg: BridgeConfig,
    mut rx: mpsc::Receiver<DecodedFrame>,
) -> anyhow::Result<()> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(8))
        .build()?;

    let mut buckets: HashMap<String, VesselBucket> = HashMap::new();
    let mut flush_tick = time::interval(Duration::from_secs(30));
    let mut hb_tick = time::interval(HEARTBEAT_INTERVAL);

    loop {
        tokio::select! {
            Some(frame) = rx.recv() => {
                if frame.ph_compensated > FDA_CRITICAL_PH && !frame.drift_suspect && frame.ph_compensated > 0.0 {
                    let urgent = UpstreamBatch {
                        gateway_eui: cfg.gateway_eui.clone(),
                        tenant_id: cfg.tenant_id.clone(),
                        urgent: true,
                        readings: vec![frame.clone()],
                    };
                    if post_batch(&client, &cfg, &urgent).await.is_err() {
                        append_spool(&cfg.spool_path, &urgent).await?;
                    }
                }
                let entry = buckets.entry(frame.dev_eui.clone()).or_insert_with(|| VesselBucket {
                    first_seen: Instant::now(),
                    samples: Vec::with_capacity(8),
                });
                entry.samples.push(frame);
            }
            _ = flush_tick.tick() => {
                let mut ready = Vec::new();
                let now = Instant::now();
                buckets.retain(|_, bucket| {
                    if now.duration_since(bucket.first_seen) >= BUCKET_WINDOW {
                        if let Some(agg) = collapse_window(&bucket.samples) {
                            ready.push(agg);
                        }
                        false
                    } else {
                        true
                    }
                });

                if !ready.is_empty() {
                    let batch = UpstreamBatch {
                        gateway_eui: cfg.gateway_eui.clone(),
                        tenant_id: cfg.tenant_id.clone(),
                        urgent: false,
                        readings: ready,
                    };
                    if post_batch(&client, &cfg, &batch).await.is_err() {
                        append_spool(&cfg.spool_path, &batch).await?;
                    } else {
                        let _ = drain_spool(&client, &cfg).await;
                    }
                }
            }
            _ = hb_tick.tick() => {
                let _ = send_lease_heartbeat(&client, &cfg).await;
            }
        }
    }
}

fn collapse_window(samples: &[DecodedFrame]) -> Option<DecodedFrame> {
    let last = samples.last()?.clone();
    let n = samples.len() as f32;
    let avg_ph = samples.iter().map(|s| s.ph_compensated).sum::<f32>() / n;
    let avg_temp = samples.iter().map(|s| s.temp_c).sum::<f32>() / n;
    Some(DecodedFrame {
        ph_compensated: (avg_ph * 1000.0).round() / 1000.0,
        temp_c: (avg_temp * 100.0).round() / 100.0,
        ..last
    })
}

async fn post_batch(client: &reqwest::Client, cfg: &BridgeConfig, batch: &UpstreamBatch) -> Result<(), ()> {
    let resp = client
        .post(&cfg.ingest_url)
        .bearer_auth(&cfg.gateway_token)
        .json(batch)
        .send()
        .await
        .map_err(|_| ())?;
    if resp.status().is_success() { Ok(()) } else { Err(()) }
}

async fn append_spool(path: &PathBuf, batch: &UpstreamBatch) -> anyhow::Result<()> {
    let mut file = OpenOptions::new().create(true).append(true).open(path).await?;
    let line = serde_json::to_string(batch)?;
    file.write_all(line.as_bytes()).await?;
    file.write_all(b"\n").await?;
    Ok(())
}

async fn drain_spool(client: &reqwest::Client, cfg: &BridgeConfig) -> anyhow::Result<()> {
    if !cfg.spool_path.exists() {
        return Ok(());
    }
    let file = File::open(&cfg.spool_path).await?;
    let mut lines = BufReader::new(file).lines();
    let mut remaining = Vec::new();
    let mut count = 0;

    while let Some(line) = lines.next_line().await? {
        count += 1;
        if count > MAX_SPOOL_LINES {
            break;
        }
        if let Ok(batch) = serde_json::from_str::<UpstreamBatch>(&line) {
            if post_batch(client, cfg, &batch).await.is_err() {
                remaining.push(line);
            }
        }
    }

    let tmp_path = cfg.spool_path.with_extension("tmp");
    if remaining.is_empty() {
        let _ = tokio::fs::remove_file(&cfg.spool_path).await;
    } else {
        tokio::fs::write(&tmp_path, remaining.join("\n") + "\n").await?;
        tokio::fs::rename(&tmp_path, &cfg.spool_path).await?;
    }
    Ok(())
}

async fn send_lease_heartbeat(client: &reqwest::Client, cfg: &BridgeConfig) -> Result<(), ()> {
    let url = format!("{}/heartbeat", cfg.ingest_url);
    let body = serde_json::json!({ "gateway_eui": cfg.gateway_eui, "tenant_id": cfg.tenant_id });
    client.post(url).bearer_auth(&cfg.gateway_token).json(&body).send().await.map(|_| ()).map_err(|_| ())
}
