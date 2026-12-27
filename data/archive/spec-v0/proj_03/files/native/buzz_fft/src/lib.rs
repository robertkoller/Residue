use rustler::{Binary, NifResult};
use std::f64::consts::PI;

const MAX_SAMPLES: usize = 1_440_000;
const WINDOW_SIZE: usize = 4096;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        malformed_pcm,
        buffer_too_large,
        unsupported_sample_rate,
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn analyze_pcm_nif(pcm_bytes: Binary, sample_rate: u32) -> NifResult<(rustler::Atom, (f64, f64, f64, f64))> {
    if sample_rate != 48_000 && sample_rate != 44_100 {
        return Err(rustler::Error::Term(Box::new(atoms::unsupported_sample_rate())));
    }

    let raw = pcm_bytes.as_slice();
    if raw.len() % 2 != 0 || raw.len() < WINDOW_SIZE * 2 {
        return Err(rustler::Error::Term(Box::new(atoms::malformed_pcm())));
    }

    let sample_count = raw.len() / 2;
    if sample_count > MAX_SAMPLES {
        return Err(rustler::Error::Term(Box::new(atoms::buffer_too_large())));
    }

    // Pre-allocate bounded slice; avoids repeated reallocs on Sonim burst chunks
    let mut samples = Vec::with_capacity(sample_count);
    for chunk in raw.chunks_exact(2) {
        let val = i16::from_le_bytes([chunk[0], chunk[1]]) as f64 / 32768.0;
        samples.push(val);
    }

    let (brood_energy, stress_energy, peak_hz) = compute_band_energies(&samples, sample_rate as f64);
    let brood_db = 10.0 * (brood_energy + 1e-12).log10();
    let stress_db = 10.0 * (stress_energy + 1e-12).log10();

    // Empirical calibration curve from 2023 Bakersfield almond yards
    let estimated_frames = ((brood_db + 42.0) * 0.28).clamp(1.0, 16.0);

    Ok((atoms::ok(), (brood_db, stress_db, peak_hz, estimated_frames)))
}

fn compute_band_energies(samples: &[f64], sample_rate: f64) -> (f64, f64, f64) {
    let mut brood_acc = 0.0;
    let mut stress_acc = 0.0;
    let mut max_mag = 0.0;
    let mut peak_hz = 0.0;
    let mut windows = 0usize;

    let bin_hz = sample_rate / WINDOW_SIZE as f64;
    let min_bin = (140.0 / bin_hz).floor() as usize;
    let max_bin = (500.0 / bin_hz).ceil() as usize;

    for start in (0..=samples.len() - WINDOW_SIZE).step_by(WINDOW_SIZE / 2) {
        let slice = &samples[start..start + WINDOW_SIZE];
        windows += 1;

        for k in min_bin..=max_bin {
            let freq = k as f64 * bin_hz;
            let mut re = 0.0;
            let mut im = 0.0;

            for (n, &x) in slice.iter().enumerate() {
                let hann = 0.5 * (1.0 - (2.0 * PI * n as f64 / (WINDOW_SIZE - 1) as f64).cos());
                let angle = 2.0 * PI * (k as f64) * (n as f64) / (WINDOW_SIZE as f64);
                let windowed = x * hann;
                re += windowed * angle.cos();
                im -= windowed * angle.sin();
            }

            let mag_sq = (re * re + im * im) / (WINDOW_SIZE as f64);
            if mag_sq > max_mag {
                max_mag = mag_sq;
                peak_hz = freq;
            }

            if (180.0..=260.0).contains(&freq) {
                brood_acc += mag_sq;
            } else if (300.0..=450.0).contains(&freq) {
                stress_acc += mag_sq;
            }
        }
    }

    let norm = (windows.max(1)) as f64;
    (brood_acc / norm, stress_acc / norm, peak_hz)
}

rustler::init!("Elixir.SkepFlow.Grading.BuzzFft", [analyze_pcm_nif]);
