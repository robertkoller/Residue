defmodule SkepFlow.Repo.Migrations.CreateVarroaLedger do
  use Ecto.Migration

  def change do
    create table(:varroa_ledger, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :organization_id, references(:organizations, type: :binary_id, on_delete: :delete_all), null: false
      add :apiary_yard_id, references(:apiary_yards, type: :binary_id, on_delete: :restrict), null: false
      add :pallet_load_id, references(:pallet_loads, type: :binary_id, on_delete: :nilify_all)

      add :alcohol_wash_mites_per_100, :float, null: false
      add :sample_bee_count, :integer, null: false, default: 300
      add :treatment_method, :string
      add :treatment_batch_lot, :string
      add :afb_positive, :boolean, null: false, default: false
      add :shb_detected, :boolean, null: false, default: false
      add :sampled_at, :utc_datetime_usec, null: false
      add :notes, :text

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:varroa_ledger, :non_negative_mites, check: "alcohol_wash_mites_per_100 >= 0.0")
    create constraint(:varroa_ledger, :valid_treatment_method,
      check: "treatment_method IS NULL OR treatment_method IN ('oxalic_vapor', 'amitraz_strip', 'formic_pro', 'thymol')"
    )

    create index(:varroa_ledger, [:apiary_yard_id, :sampled_at])
    create index(:varroa_ledger, [:organization_id, :afb_positive])

    alter table(:pallet_loads) do
      add :cdfa_cleared_until, :utc_datetime_usec
    end
  end
end
