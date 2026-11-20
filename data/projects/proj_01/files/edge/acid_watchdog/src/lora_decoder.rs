use serde::{Deserialize, Serialize};
use thiserror::Error;

const NERNST_SLOPE_25C_MV: f32 = 59.16;
const KELVIN_OFFSET: f32 = 273.15;
const REFERENCE_TEMP_K: f32 = 298.15;
const HIGH_SALINITY_THRESHOLD_PCT: f32 = 8.0;
const DRIFT_RECAL_INTERVAL_DAYS: u16 = 10;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProbeProfile {
    pub dev_eui: String,
    pub salinity_pct: f32,
    pub probe_age_days: u16,
    pub zero_offset_mv: f32,
    pub glass_slope_pct: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DecodedFrame {
    pub dev_eui: String,
    pub seq: u16,
    pub ph_raw: f32,
    pub ph_compensated: f32,
    pub temp_c: f32,
    pub mv_signal: f32,
    pub salinity_drift_mv: f32,
    pub ambient_rh_pct: f32,
    pub battery_mv: u16,
    pub drift_suspect: bool,
    pub calibration_recommended: bool,
}

#[derive(Debug, Error)]
pub enum DecodeError {
    #[error("unsupported fport {0}")]
    UnsupportedPort(u8),
    #[error("truncated payload: expected {expected} bytes, got {actual}")]
    TruncatedPayload { expected: usize, actual: usize },
    #[error("out-of-range temperature reading: {0} C")]
    InvalidTemp(f32),
}

pub fn decode_payload(
    fport: u8,
    bytes: &[u8],
    profile: &ProbeProfile,
) -> Result<DecodedFrame, DecodeError> {
    match fport {
        2 => decode_telemetry_v2(bytes, profile),
        3 => decode_diagnostic_v3(bytes, profile),
        other => Err(DecodeError::UnsupportedPort(other)),
    }
}

fn decode_telemetry_v2(bytes: &[u8], profile: &ProbeProfile) -> Result<DecodedFrame, DecodeError> {
    if bytes.len() < 12 {
        return Err(DecodeError::TruncatedPayload {
            expected: 12,
            actual: bytes.len(),
        });
    }

    let seq = u16::from_be_bytes([bytes[0], bytes[1]]);
    let mv_raw = i16::from_be_bytes([bytes[2], bytes[3]]) as f32 / 10.0;
    let temp_c = i16::from_be_bytes([bytes[4], bytes[5]]) as f32 / 100.0;
    let ambient_rh_pct = u16::from_be_bytes([bytes[6], bytes[7]]) as f32 / 10.0;
    let battery_mv = u16::from_be_bytes([bytes[8], bytes[9]]);
    let flags = u16::from_be_bytes([bytes[10], bytes[11]]);

    if !(-10.0..=65.0).contains(&temp_c) {
        return Err(DecodeError::InvalidTemp(temp_c));
    }

    let temp_k = temp_c + KELVIN_OFFSET;
    let slope_factor = (profile.glass_slope_pct.clamp(75.0, 105.0)) / 100.0;
    let nernst_mv = NERNST_SLOPE_25C_MV * (temp_k / REFERENCE_TEMP_K) * slope_factor;

    let mv_adj = mv_raw - profile.zero_offset_mv;
    let ph_raw = 7.0 - (mv_raw / NERNST_SLOPE_25C_MV);

    // High-NaCl pepper mashes (8%+ salinity) accelerate KCl junction fouling.
    // Apply conservative sodium-ion junction offset and flag probes past 10 days.
    let salinity_drift_mv = if profile.salinity_pct >= HIGH_SALINITY_THRESHOLD_PCT {
        (profile.salinity_pct - HIGH_SALINITY_THRESHOLD_PCT) * 1.45
    } else {
        0.0
    };

    let ph_compensated = (7.0 - ((mv_adj - salinity_drift_mv) / nernst_mv)).clamp(0.0, 14.0);
    let junction_fault_bit = (flags & 0x0004) != 0;
    let overdue_cal = profile.salinity_pct >= HIGH_SALINITY_THRESHOLD_PCT
        && profile.probe_age_days >= DRIFT_RECAL_INTERVAL_DAYS;

    Ok(DecodedFrame {
        dev_eui: profile.dev_eui.clone(),
        seq,
        ph_raw: (ph_raw * 1000.0).round() / 1000.0,
        ph_compensated: (ph_compensated * 1000.0).round() / 1000.0,
        temp_c,
        mv_signal: mv_raw,
        salinity_drift_mv,
        ambient_rh_pct,
        battery_mv,
        drift_suspect: junction_fault_bit || overdue_cal,
        calibration_recommended: overdue_cal || profile.glass_slope_pct < 88.0,
    })
}

fn decode_diagnostic_v3(bytes: &[u8], profile: &ProbeProfile) -> Result<DecodedFrame, DecodeError> {
    if bytes.len() < 8 {
        return Err(DecodeError::TruncatedPayload {
            expected: 8,
            actual: bytes.len(),
        });
    }
    let seq = u16::from_be_bytes([bytes[0], bytes[1]]);
    let battery_mv = u16::from_be_bytes([bytes[2], bytes[3]]);
    let ref_impedance_kohm = u16::from_be_bytes([bytes[4], bytes[5]]);
    let temp_c = i16::from_be_bytes([bytes[6], bytes[7]]) as f32 / 100.0;

    Ok(DecodedFrame {
        dev_eui: profile.dev_eui.clone(),
        seq,
        ph_raw: 0.0,
        ph_compensated: 0.0,
        temp_c,
        mv_signal: 0.0,
        salinity_drift_mv: 0.0,
        ambient_rh_pct: 0.0,
        battery_mv,
        drift_suspect: ref_impedance_kohm > 450,
        calibration_recommended: ref_impedance_kohm > 350,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_habanero_mash_frame_with_salinity_warning() {
        let profile = ProbeProfile {
            dev_eui: "a84041000181c309".into(),
            salinity_pct: 9.5,
            probe_age_days: 12,
            zero_offset_mv: 2.0,
            glass_slope_pct: 96.0,
        };
        // seq=42, mv=182.0 (+1820), temp=21.50C (2150), rh=74.2% (742), batt=3560mV, flags=0
        let payload = [0x00, 0x2A, 0x07, 0x1C, 0x08, 0x66, 0x02, 0xE6, 0x0D, 0xE8, 0x00, 0x00];
        let frame = decode_payload(2, &payload, &profile).unwrap();
        assert!(frame.ph_compensated < 4.30);
        assert!(frame.drift_suspect);
        assert!(frame.calibration_recommended);
    }
}
