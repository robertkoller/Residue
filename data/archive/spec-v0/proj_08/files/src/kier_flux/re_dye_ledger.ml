open Lwt.Syntax
open Caqti_request.Infix
open Caqti_type.Std

let fee_cents_per_kg = 18
let sla_delta_e_limit = 1.20

type batch_settlement = {
  batch_id : string;
  customer_code : string;
  dyed_kg : float;
  recipe_id : string;
  generated_by_oracle : bool;
  measured_delta_e : float;
}

(* Half-built EDI-856 ASN integration for three boutique outdoor apparel brands *)
let edi_856_enabled_customers = [ "FJORD_SHELL"; "RIDGE_MERINO"; "ALPINE_LOOM" ]

let maybe_queue_edi_856 ~customer_code ~batch_id ~dyed_kg =
  if List.mem customer_code edi_856_enabled_customers then
    (* TODO(roadmap/edi-856): sign AS2 envelope and push ST*856*0001 to brand SFTP/VAN *)
    Printf.sprintf "EDI856_STUB_QUEUED:%s:%s:%.2fkg" customer_code batch_id dyed_kg
  else
    "EDI856_NOT_CONFIGURED"

let evaluate_sla_rebate (s : batch_settlement) =
  let throughput_fee_cents = int_of_float (Float.round (s.dyed_kg *. float_of_int fee_cents_per_kg)) in
  let sla_triggered = s.generated_by_oracle && s.measured_delta_e >. sla_delta_e_limit in
  let rebate_cents =
    if sla_triggered then
      (* Full throughput fee waived plus $12.50/batch re-dye chemical credit *)
      throughput_fee_cents + 1250
    else
      0
  in
  (throughput_fee_cents, rebate_cents, sla_triggered)

let insert_rebate_req =
  (tup4 string string float (tup3 int int bool) ->. unit)
    "INSERT INTO re_dye_rebates \
     (batch_id, original_recipe_id, measured_delta_e, throughput_fee_cents, rebate_cents, sla_triggered) \
     VALUES ($1::uuid, $2::uuid, $3, $4, $5, $6)"

let select_unsynced_summary_req =
  (unit ->* tup4 string int int bool)
    "SELECT b.customer_code, r.throughput_fee_cents, r.rebate_cents, r.sla_triggered \
     FROM re_dye_rebates r \
     JOIN dye_batches b ON b.batch_id = r.batch_id \
     WHERE r.synced_to_aws_at IS NULL"

let settle_batch (module Db : Caqti_lwt.CONNECTION) (s : batch_settlement) =
  let (fee_cents, rebate_cents, sla_triggered) = evaluate_sla_rebate s in
  let* res = Db.exec insert_rebate_req (s.batch_id, s.recipe_id, s.measured_delta_e, (fee_cents, rebate_cents, sla_triggered)) in
  match res with
  | Error e -> Lwt.return_error (Caqti_error.show e)
  | Ok () ->
      let asn_status = maybe_queue_edi_856 ~customer_code:s.customer_code ~batch_id:s.batch_id ~dyed_kg:s.dyed_kg in
      Lwt.return_ok (fee_cents, rebate_cents, sla_triggered, asn_status)

let build_nightly_aws_payload (module Db : Caqti_lwt.CONNECTION) ~plant_id =
  let* rows = Db.collect_list select_unsynced_summary_req () in
  match rows with
  | Error e -> Lwt.return_error (Caqti_error.show e)
  | Ok items ->
      let total_fee = List.fold_left (fun acc (_, f, _, _) -> acc + f) 0 items in
      let total_rebate = List.fold_left (fun acc (_, _, r, _) -> acc + r) 0 items in
      let sla_misses = List.fold_left (fun acc (_, _, _, miss) -> if miss then acc + 1 else acc) 0 items in
      let payload = `Assoc [
        ("plant_id", `String plant_id);
        ("batch_count", `Int (List.length items));
        ("gross_fee_cents", `Int total_fee);
        ("rebate_cents", `Int total_rebate);
        ("sla_misses", `Int sla_misses);
      ] in
      Lwt.return_ok (Yojson.Safe.to_string payload)

let post_settle_handler request =
  let* body = Dream.body request in
  match Yojson.Safe.from_string body with
  | exception Yojson.Json_error msg ->
      Dream.json ~status:`Bad_Request (Printf.sprintf {|{"error":"invalid_json","detail":%S}|} msg)
  | json ->
      let open Yojson.Safe.Util in
      let s = {
        batch_id = json |> member "batch_id" |> to_string;
        customer_code = json |> member "customer_code" |> to_string;
        dyed_kg = json |> member "dyed_kg" |> to_float;
        recipe_id = json |> member "recipe_id" |> to_string;
        generated_by_oracle = json |> member "generated_by_oracle" |> to_bool;
        measured_delta_e = json |> member "measured_delta_e" |> to_float;
      } in
      Dream.sql request (fun db ->
        let* res = settle_batch db s in
        match res with
        | Ok (fee, rebate, sla, asn) ->
            Dream.json (Printf.sprintf {|{"throughput_fee_cents":%d,"rebate_cents":%d,"sla_triggered":%b,"asn_status":%S}|} fee rebate sla asn)
        | Error e -> Dream.json ~status:`Internal_Server_Error (Printf.sprintf {|{"error":%S}|} e))
