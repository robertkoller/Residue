use rustler::{Encoder, Env, NifResult, Term};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        truncated_lorawan_frame,
        invalid_magic_header,
        sample_length_mismatch,
        insufficient_baseline,
    }
}

const HEADER_LEN: usize = 12;
const MIN_FRAME_LEN: usize = 16;
const MAGIC_BYTES: [u8; 2] = [0xBA, 0xFF];

#[derive(Debug, rustler::NifStruct)]
#[module = "BaffleOps.Sonar.EchoFrame"]
pub struct EchoFrame {
    pub manhole_id: u32,
    pub transducer_temp_c: f32,
    pub fatberg_depth_mm: u16,
    pub interceptor_baffle_score: u8,
    pub echo_bins: Vec<u16>,
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn decode_echo_frame<'a>(env: Env<'a>, payload: rustler::Binary<'a>) -> NifResult<Term<'a>> {
    let bytes = payload.as_slice();

    // WORKAROUND: LoRaWAN gateways occasionally drop trailing packets leaving a
    // 12-byte header only. Earlier unchecked slice indexing panicked/segfaulted the BEAM.
    if bytes.len() < MIN_FRAME_LEN {
        return Ok((atoms::error(), atoms::truncated_lorawan_frame()).encode(env));
    }

    if bytes[0..2] != MAGIC_BYTES {
        return Ok((atoms::error(), atoms::invalid_magic_header()).encode(env));
    }

    let manhole_id = u32::from_be_bytes([bytes[2], bytes[3], bytes[4], bytes[5]]);
    let raw_temp = i16::from_be_bytes([bytes[6], bytes[7]]);
    let transducer_temp_c = (raw_temp as f32) / 100.0;
    let sample_count = u16::from_be_bytes([bytes[8], bytes[9]]) as usize;
    let baffle_flag = bytes[10];
    let gain_db = bytes[11];

    let expected_len = HEADER_LEN + (sample_count * 2);
    if bytes.len() < expected_len || sample_count == 0 {
        return Ok((atoms::error(), atoms::sample_length_mismatch()).encode(env));
    }

    let mut echo_bins = Vec::with_capacity(sample_count);
    for chunk in bytes[HEADER_LEN..expected_len].chunks_exact(2) {
        echo_bins.push(u16::from_be_bytes([chunk[0], chunk[1]]));
    }

    let fatberg_depth_mm = estimate_fatberg_depth(&echo_bins, transducer_temp_c);
    let interceptor_baffle_score = compute_baffle_score(&echo_bins, baffle_flag, gain_db);

    let frame = EchoFrame {
        manhole_id,
        transducer_temp_c,
        fatberg_depth_mm,
        interceptor_baffle_score,
        echo_bins,
    };

    Ok((atoms::ok(), frame).encode(env))
}

#[rustler::nif]
pub fn compute_attenuation_slope<'a>(env: Env<'a>, depths_mm: Vec<u16>) -> NifResult<Term<'a>> {
    if depths_mm.len() < 7 {
        return Ok((atoms::error(), atoms::insufficient_baseline()).encode(env));
    }

    // TODO(road-3): replace simple linear slope with Kalman-smoothed 30-day
    // attenuation model before enabling automated jet-vac truck dispatch.
    let n = depths_mm.len() as f64;
    let mut sum_x = 0.0;
    let mut sum_y = 0.0;
    let mut sum_xy = 0.0;
    let mut sum_xx = 0.0;

    for (idx, &depth) in depths_mm.iter().enumerate() {
        let x = idx as f64;
        let y = depth as f64;
        sum_x += x;
        sum_y += y;
        sum_xy += x * y;
        sum_xx += x * x;
    }

    let denom = (n * sum_xx) - (sum_x * sum_x);
    let slope = if denom.abs() < f64::EPSILON { 0.0 } else { ((n * sum_xy) - (sum_x * sum_y)) / denom };

    Ok((atoms::ok(), slope).encode(env))
}

fn estimate_fatberg_depth(bins: &[u16], temp_c: f32) -> u16 {
    let speed_of_sound_mps = 331.3 + (0.606 * temp_c);
    let peak_idx = bins
        .iter()
        .enumerate()
        .max_by_key(|&(_, amp)| amp)
        .map(|(i, _)| i)
        .unwrap_or(0);

    // Each bin represents 25 microseconds of two-way acoustic travel
    let one_way_sec = (peak_idx as f32 * 25.0e-6) / 2.0;
    (one_way_sec * speed_of_sound_mps * 1000.0).round() as u16
}

fn compute_baffle_score(bins: &[u16], baffle_flag: u8, gain_db: u8) -> u8 {
    let avg_amp: u32 = bins.iter().map(|&b| b as u32).sum::<u32>() / (bins.len() as u32);
    let base: i32 = if baffle_flag == 0x01 { 90 } else { 45 };
    let penalty: i32 = (avg_amp as i32 / 120) + (gain_db as i32 / 10);
    (base - penalty).clamp(0, 100) as u8
}

rustler::init!(
    "Elixir.BaffleOps.Sonar.FatbergEchoNif",
    [decode_echo_frame, compute_attenuation_slope]
);
