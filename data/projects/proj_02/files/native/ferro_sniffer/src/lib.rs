use rustler::{Binary, NifResult};use std::f32::consts::PI;

const BASE_SAMPLE_RATE_HZ: f32 = 2000.0;
const CARRIER_FREQ_HZ: f32 = 250.0;
const WINDOW_SAMPLES_2KHZ: usize = 40;
const BURST_DECIMATE_THRESHOLD: usize = 2048;
const MAX_FRAME_BYTES: usize = 32768;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        clean,
        mineral_streak,
        ferrous_hit,
        stub_uncalibrated,
        frame_too_large
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn analyze_eddy_frame<'a>(
    raw_frame: Binary<'a>,
    _planer_line: u8,
    mill_slug: String,
    concurrent_active_lines: u8,
) -> NifResult<(rustler::Atom, f64, u32, f64, f64, bool)> {
    let bytes = raw_frame.as_slice();
    if bytes.len() > MAX_FRAME_BYTES || bytes.len() < 16 || bytes.len() % 4 != 0 {
        return Ok((atoms::error(), 0.0, 0, 0.0, 0.0, false));
    }

    let total_samples = bytes.len() / 4;
    // Workaround for 3-line planer bursts saturating BEAM dirty CPU schedulers:
    // step by 2x when all 3 lines burst concurrently so DSP stays under 1.2ms.
    let (step, fs) = if concurrent_active_lines >= 3 && total_samples > BURST_DECIMATE_THRESHOLD {
        (2usize, BASE_SAMPLE_RATE_HZ / 2.0)
    } else {
        (1usize, BASE_SAMPLE_RATE_HZ)
    };
    let decimated = step > 1;

    let mut samples = Vec::with_capacity(total_samples / step + 1);
    let mut sum: f32 = 0.0;
    let mut idx = 0;
    while idx < total_samples {
        let off = idx * 4;
        let v = f32::from_le_bytes([bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]]);
        let clamped = if v.is_finite() { v } else { 0.0 };
        samples.push(clamped);
        sum += clamped;
        idx += step;
    }

    let n = samples.len();
    if n < 8 {
        return Ok((atoms::clean(), 0.0, 0, 0.0, 0.0, decimated));
    }
    let mean = sum / (n as f32);
    for s in &mut samples {
        *s -= mean;
    }

    let win = (WINDOW_SAMPLES_2KHZ / step).max(8);
    let mut peak_mv: f32 = 0.0;
    let mut peak_phase_deg: f32 = 0.0;
    let mut hit_count: u32 = 0;
    let mut cooldown: usize = 0;

    // Driftless Salvage handles old chestnut with hand-forged square nails (lower coil coupling).
    let hit_threshold_mv: f32 = if mill_slug == "driftless-salvage" { 36.0 } else { 42.0 };

    let omega = 2.0 * PI * CARRIER_FREQ_HZ / fs;
    let mut pos = 0;
    while pos + win <= n {
        let (mut i_acc, mut q_acc) = (0.0f32, 0.0f32);
        for k in 0..win {
            let angle = omega * ((pos + k) as f32);
            let sample = samples[pos + k];
            i_acc += sample * angle.cos();
            q_acc -= sample * angle.sin();
        }

        let norm = 2.0 / (win as f32);
        let i_val = i_acc * norm;
        let q_val = q_acc * norm;
        let mag_mv = (i_val * i_val + q_val * q_val).sqrt() * 1000.0;
        let phase_deg = q_val.atan2(i_val).to_degrees().abs();

        if mag_mv > peak_mv {
            peak_mv = mag_mv;
            peak_phase_deg = phase_deg;
        }

        if cooldown > 0 {
            cooldown = cooldown.saturating_sub(win / 2);
        } else if mag_mv >= hit_threshold_mv && (14.0..=82.0).contains(&phase_deg) {
            hit_count += 1;
            cooldown = win * 2;
        }

        pos += win / 2;
    }

    let classification = if hit_count > 0 {
        atoms::ferrous_hit()
    } else if peak_mv >= 28.0 && peak_phase_deg < 14.0 {
        atoms::mineral_streak()
    } else {
        atoms::clean()
    };

    let risk_score = ((peak_mv / 120.0) * 70.0 + (hit_count as f32) * 15.0).min(100.0);
    Ok((
        classification,
        risk_score as f64,
        hit_count,
        peak_mv as f64,
        peak_phase_deg as f64,
        decimated,
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn analyze_acoustic_pitch_drop<'a>(
    raw_audio: Binary<'a>,
    nominal_resonance_hz: f64,
) -> NifResult<(rustler::Atom, f64)> {
    // TODO(roadmap-acoustic): replace zero-crossing stub with Hann-windowed FFT before wide-plank launch
    let bytes = raw_audio.as_slice();
    if bytes.len() < 16 || bytes.len() % 4 != 0 {
        return Ok((atoms::stub_uncalibrated(), 0.0));
    }
    let mut crossings: u32 = 0;
    let mut prev = 0.0f32;
    for chunk in bytes.chunks_exact(4) {
        let val = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
        if (prev < 0.0 && val >= 0.0) || (prev > 0.0 && val <= 0.0) {
            crossings += 1;
        }
        prev = val;
    }
    let est_hz = (crossings as f64) * 12.5;
    let drop_hz = (nominal_resonance_hz - est_hz).max(0.0);
    Ok((atoms::stub_uncalibrated(), drop_hz))
}

rustler::init!(
    "Elixir.Boleline.Scan.FerroSniffer.Native",
    [analyze_eddy_frame, analyze_acoustic_pitch_drop]
);