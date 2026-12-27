defmodule BaffleOps.Repo.Migrations.CreateGreaseManifestLedger do
  use Ecto.Migration

  def up do
    create table(:hauler_trucks, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :district_id, references(:municipal_districts, type: :binary_id), null: false
      add :company_name, :string, null: false
      add :dot_number, :string, null: false
      add :rated_capacity_gallons, :integer, null: false
      add :active, :boolean, default: true, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:hauler_trucks, [:district_id, :dot_number])

    create table(:grease_manifest_ledger, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :district_id, references(:municipal_districts, type: :binary_id), null: false
      add :establishment_id, references(:food_service_establishments, type: :binary_id), null: false
      add :hauler_truck_id, references(:hauler_trucks, type: :binary_id), null: false
      add :manifest_number, :string, null: false
      add :event_type, :string, null: false
      add :gallons_pumped, :integer
      add :gallons_discharged, :integer
      add :rendering_facility_name, :string
      add :pumped_at, :utc_datetime_usec, null: false
      add :received_at, :utc_datetime_usec
      add :custody_sha256, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:grease_manifest_ledger, [:district_id, :manifest_number, :event_type])
    create index(:grease_manifest_ledger, [:hauler_truck_id, :pumped_at])
    create index(:grease_manifest_ledger, [:establishment_id, :pumped_at])

    execute """
    CREATE OR REPLACE FUNCTION prevent_ledger_mutation()
    RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'grease_manifest_ledger is append-only';
    END;
    $$ LANGUAGE plpgsql;
    """

    execute """
    CREATE TRIGGER grease_manifest_ledger_immutable
    BEFORE UPDATE OR DELETE ON grease_manifest_ledger
    FOR EACH ROW EXECUTE FUNCTION prevent_ledger_mutation();
    """
  end

  def down do
    execute "DROP TRIGGER IF EXISTS grease_manifest_ledger_immutable ON grease_manifest_ledger"
    execute "DROP FUNCTION IF EXISTS prevent_ledger_mutation()"
    drop table(:grease_manifest_ledger)
    drop table(:hauler_trucks)
  end
end
