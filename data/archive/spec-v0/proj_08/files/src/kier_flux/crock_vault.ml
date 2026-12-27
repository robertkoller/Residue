open Lwt.Syntax
open Caqti_request.Infix
open Caqti_type.Std

type dispense_cmd = {
  batch_id : string;
  recipe_id : string;
  cert_lot_id : string;
  grams_dispensed : float;
  client_idempotency_key : string;
  operator_badge : string;
}

type mrsl_check = {
  zdhc_level : int;
  qty_kg_remaining : float;
  expired : bool;
  cas_verified : bool;
}

let select_mrsl_lot_req =
  (string ->? tup4 int float bool bool)
    "SELECT zdhc_level, qty_kg_remaining, (expires_on < CURRENT_DATE), cas_verified \
     FROM mrsl_cert_lots WHERE cert_lot_id = $1::uuid"

let insert_dispense_idempotent_req =
  (tup4 string string string (tup3 float string string) ->? string)
    "INSERT INTO dispense_events \
     (batch_id, recipe_id, cert_lot_id, grams_dispensed, client_idempotency_key, operator_badge) \
     VALUES ($1::uuid, $2::uuid, $3::uuid, $4, $5, $6) \
     ON CONFLICT (client_idempotency_key) DO NOTHING \
     RETURNING event_id::text"

let decrement_drum_req =
  (tup2 float string ->. unit)
    "UPDATE mrsl_cert_lots SET qty_kg_remaining = GREATEST(0, qty_kg_remaining - $1) \
     WHERE cert_lot_id = $2::uuid"

let validate_mrsl_lot (m : mrsl_check) ~(needed_kg : float) =
  if m.expired then Error "mrsl_lot_expired"
  else if not m.cas_verified then Error "cas_unverified_quarantine"
  else if m.zdhc_level < 1 || m.zdhc_level > 3 then Error "invalid_zdhc_conformance_level"
  else if m.qty_kg_remaining < needed_kg then Error "insufficient_drum_inventory"
  else Ok ()

(* Dedupes wet-floor glove double-taps via client_idempotency_key before touching drum inventory *)
let record_dispense (module Db : Caqti_lwt.CONNECTION) (cmd : dispense_cmd) =
  let needed_kg = cmd.grams_dispensed /. 1000.0 in
  let* lot_res = Db.find_opt select_mrsl_lot_req cmd.cert_lot_id in
  match lot_res with
  | Error e -> Lwt.return_error (Caqti_error.show e)
  | Ok None -> Lwt.return_error "cert_lot_not_found"
  | Ok (Some (zdhc_level, qty_kg_remaining, expired, cas_verified)) ->
      (match validate_mrsl_lot { zdhc_level; qty_kg_remaining; expired; cas_verified } ~needed_kg with
       | Error reason -> Lwt.return_error reason
       | Ok () ->
           let* ins_res =
             Db.find_opt insert_dispense_idempotent_req
               (cmd.batch_id, cmd.recipe_id, cmd.cert_lot_id,
                (cmd.grams_dispensed, cmd.client_idempotency_key, cmd.operator_badge))
           in
           (match ins_res with
            | Error e -> Lwt.return_error (Caqti_error.show e)
            | Ok None ->
                (* Duplicate key from tablet retry or nitrile-glove double-tap; do NOT decrement drum again *)
                Lwt.return_ok `Deduplicated
            | Ok (Some event_id) ->
                let* dec_res = Db.exec decrement_drum_req (needed_kg, cmd.cert_lot_id) in
                (match dec_res with
                 | Ok () -> Lwt.return_ok (`Recorded event_id)
                 | Error e -> Lwt.return_error (Caqti_error.show e))))

let post_dispense_handler request =
  let* body = Dream.body request in
  match Yojson.Safe.from_string body with
  | exception Yojson.Json_error msg ->
      Dream.json ~status:`Bad_Request (Printf.sprintf {|{"error":"invalid_json","detail":%S}|} msg)
  | json ->
      let open Yojson.Safe.Util in
      let cmd = {
        batch_id = json |> member "batch_id" |> to_string;
        recipe_id = json |> member "recipe_id" |> to_string;
        cert_lot_id = json |> member "cert_lot_id" |> to_string;
        grams_dispensed = json |> member "grams_dispensed" |> to_float;
        client_idempotency_key = json |> member "client_idempotency_key" |> to_string;
        operator_badge = json |> member "operator_badge" |> to_string;
      } in
      Dream.sql request (fun db ->
        let* res = record_dispense db cmd in
        match res with
        | Ok (`Recorded event_id) ->
            Dream.json ~status:`Created (Printf.sprintf {|{"status":"recorded","event_id":%S}|} event_id)
        | Ok `Deduplicated ->
            Dream.json ~status:`OK {|{"status":"deduplicated"}|}
        | Error reason ->
            Dream.json ~status:`Unprocessable_Entity (Printf.sprintf {|{"error":%S}|} reason))
