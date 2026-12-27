import json
import os
import socket
from dataclasses import dataclass
from typing import Dict, List, Optional

import numpy as np
from scipy.optimize import lsq_linear

SOCK_PATH = os.environ.get("KIER_ORACLE_SOCK", "/run/kierflux/kier_oracle.sock")
WAVELENGTHS_NM = np.arange(400, 710, 10)  # 31 bands: 400nm..700nm
OBA_FLUORESCENCE_MASK = (WAVELENGTHS_NM >= 420) & (WAVELENGTHS_NM <= 450)


@dataclass
class SolveResult:
    concentrations_gpl: Dict[str, float]
    predicted_ks: List[float]
    residual_norm: float
    solver_degraded: bool
    note: Optional[str] = None


def reflectance_to_ks(r: np.ndarray) -> np.ndarray:
    # Clamp R away from 0 and 1; UV-fluorescing OBAs can push apparent R > 1.0
    r_safe = np.clip(r, 0.002, 0.995)
    return ((1.0 - r_safe) ** 2) / (2.0 * r_safe)


def has_oba_fluorescence(target_reflectance: np.ndarray) -> bool:
    # Optical brighteners emit in 420-450nm under D65 UV-included, causing R > 1.02
    return bool(np.any(target_reflectance[OBA_FLUORESCENCE_MASK] > 1.015))


def solve_recipe(
    target_reflectance: np.ndarray,
    substrate_reflectance: np.ndarray,
    dye_unit_ks: Dict[str, np.ndarray],
    is_heather_melange: bool = False,
) -> SolveResult:
    ks_target = reflectance_to_ks(target_reflectance)
    ks_sub = reflectance_to_ks(substrate_reflectance)
    delta_ks = np.maximum(ks_target - ks_sub, 0.0)

    dye_names = list(dye_unit_ks.keys())
    basis = np.column_stack([dye_unit_ks[name] for name in dye_names])

    # Workaround: 4-color heather melange + OBA fluorescence stalls TRF trust-region solver.
    # Mask the 420-450nm emission bump and cap iterations so the NUC sidecar never times out.
    oba_active = has_oba_fluorescence(target_reflectance)
    degraded = is_heather_melange and oba_active and len(dye_names) >= 4
    if degraded:
        keep = ~OBA_FLUORESCENCE_MASK
        basis_fit = basis[keep, :]
        y_fit = delta_ks[keep]
        max_iter = 60
        note = "heather_oba_band_masked"
    else:
        basis_fit = basis
        y_fit = delta_ks
        max_iter = 250
        note = None

    opt = lsq_linear(
        basis_fit,
        y_fit,
        bounds=(0.0, 85.0),  # g/L practical upper bound for jet-dyeing bath
        method="trf",
        max_iter=max_iter,
    )
    concs = {name: round(float(val), 4) for name, val in zip(dye_names, opt.x) if val > 0.0005}
    pred_ks = (ks_sub + basis @ opt.x).tolist()
    return SolveResult(
        concentrations_gpl=concs,
        predicted_ks=[round(v, 5) for v in pred_ks],
        residual_norm=round(float(np.linalg.norm(opt.fun)), 5),
        solver_degraded=degraded,
        note=note,
    )


def beck_to_jet_transfer(source_recipe: Dict[str, float], liquor_ratio_from: float, liquor_ratio_to: float) -> Dict[str, float]:
    # TODO(roadmap/multi-plant): incorporate HT jet exhaustion curve vs atmospheric beck
    scale = liquor_ratio_from / max(liquor_ratio_to, 1.0)
    return {k: round(v * scale, 4) for k, v in source_recipe.items()}


def handle_payload(raw: bytes) -> bytes:
    req = json.loads(raw.decode("utf-8"))
    target = np.asarray(req["target_reflectance"], dtype=np.float64)
    substrate = np.asarray(req["substrate_reflectance"], dtype=np.float64)
    dyes = {k: np.asarray(v, dtype=np.float64) for k, v in req["dye_unit_ks"].items()}
    res = solve_recipe(target, substrate, dyes, bool(req.get("is_heather_melange", False)))
    return json.dumps(res.__dict__).encode("utf-8")


def serve_unix_socket(sock_path: str = SOCK_PATH) -> None:
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    os.makedirs(os.path.dirname(sock_path), exist_ok=True)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as srv:
        srv.bind(sock_path)
        srv.listen(16)
        while True:
            conn, _ = srv.accept()
            with conn:
                data = conn.recv(65536)
                if data:
                    conn.sendall(handle_payload(data))


if __name__ == "__main__":
    serve_unix_socket()
