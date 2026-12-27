open Lwt.Syntax
open Caqti_request.Infix
open Caqti_type.Std

type greige_intake = {
  roll_id : string;
  mill_lot_code : string;
  fiber_spec : string;
  raw_weight_kg : float;
  moisture_regain_pct : float;
  shrinkage_allowance_pct : float;
}

type telemetry_sample = {
  vat_id : string;
  batch_id : string option;
  temp_c : float;
  pressure_bar : float;
  flow_lpm : float;
  ph : float;
}

let hach_titration_enabled =
  match Sys.getenv_opt "KF_ENABLE_HACH_TITRATION" with
  | Some "1" | Some "true" -> true
  | _ -> false

(* Compute billable dry-adjusted kg after moisture regain and shrinkage allowance *)
let compute_billable_kg (g : greige_intake) (actual_dyed_kg : float) : float =
  let dry_factor = 1.0 /. (1.0 +. (g.moisture_regain_pct /. 100.0)) in
  let net_raw_kg = g.raw_weight_kg *. dry_factor in
  let min_expected_kg = net_raw_kg *. (1.0 -. (g.shrinkage_allowance_pct /. 100.0)) in
  if actual_dyed_kg < min_expected_kg then
    (* Mill absorbs excess shrinkage loss; bill only on recovered output *)
    actual_dyed_kg
  else
    actual_dyed_kg

(* TODO(roadmap/hach): wire inline Hach EZ1000 Modbus register 40112 for CaCO3 ppm *)
let adjust_sequestering_for_hardness ~base_gpl ~water_hardness_ppm =
  if not hach_titration_enabled then base_gpl
  else
    match water_hardness_ppm with
    | None -> base_gpl
    | Some ppm when ppm <= 35.0 -> base_gpl
    | Some ppm ->
        (* Linear 0.015 g/L EDTA-free sequestrant bump per ppm above 35 ppm, capped at 2.5x *)
        let delta = (ppm -. 35.0) *. 0.015 in
        Float.min (base_gpl *. 2.5) (base_gpl +. delta)

let insert_telemetry_req =
  (tup2 string (tup4 (option string) float float (tup2 float float)) ->. unit)
    "INSERT INTO vat_telemetry (time, vat_id, batch_id, temp_c, pressure_bar, flow_lpm, ph) \
     VALUES (now(), $1, $2, $3, $4, $5, $6)"

let select_intake_req =
  (string ->? tup4 string string (tup2 float float) float)
    "SELECT mill_lot_code, fiber_spec, raw_weight_kg, moisture_regain_pct, shrinkage_allowance_pct \
     FROM greige_rolls WHERE roll_id = $1::uuid"

let record_vat_telemetry (module Db : Caqti_lwt.CONNECTION) (s : telemetry_sample) =
  let payload = (s.vat_id, (s.batch_id, s.temp_c, s.pressure_bar, (s.flow_lpm, s.ph))) in
  let* res = Db.exec insert_telemetry_req payload in
  match res with
  | Ok () -> Lwt.return_ok ()
  | Error err -> Lwt.return_error (Caqti_error.show err)

let post_telemetry_handler request =
  let* body = Dream.body request in
  match Yojson.Safe.from_string body with
  | exception Yojson.Json_error msg ->
      Dream.json ~status:`Bad_Request (Printf.sprintf {|{"error":"invalid_json","detail":%S}|} msg)
  | json ->
      let open Yojson.Safe.Util in
      let sample = {
        vat_id = json |> member "vat_id" |> to_string;
        batch_id = json |> member "batch_id" |> to_string_option;
        temp_c = json |> member "temp_c" |> to_float;
        pressure_bar = json |> member "pressure_bar" |> to_float;
        flow_lpm = json |> member "flow_lpm" |> to_float;
        ph = json |> member "ph" |> to_float;
      } in
      Dream.sql request (fun db ->
        let* r = record_vat_telemetry db sample in
        match r with
        | Ok () -> Dream.json ~status:`Accepted {|{"status":"ingested"}|}
        | Error e -> Dream.json ~status:`Internal_Server_Error (Printf.sprintf {|{"error":%S}|} e))

let get_greige_intake_handler request =
  let roll_id = Dream.param request "roll_id" in
  Dream.sql request (fun (module Db : Caqti_lwt.CONNECTION) ->
    let* res = Db.find_opt select_intake_req roll_id in
    match res with
    | Ok (Some (lot, fiber, (raw_kg, regain), shrink)) ->
        let intake = {
          roll_id;
          mill_lot_code = lot;
          fiber_spec = fiber;
          raw_weight_kg = raw_kg;
          moisture_regain_pct = regain;
          shrinkage_allowance_pct = shrink;
        } in
        let billable = compute_billable_kg intake raw_kg in
        Dream.json (Printf.sprintf {|{"mill_lot_code":%S,"fiber_spec":%S,"billable_kg_est":%.3f}|} lot fiber billable)
    | Ok None -> Dream.json ~status:`Not_Found {|{"error":"roll_not_found"}|}
    | Error err -> Dream.json ~status:`Internal_Server_Error (Printf.sprintf {|{"error":%S}|} (Caqti_error.show err)))
