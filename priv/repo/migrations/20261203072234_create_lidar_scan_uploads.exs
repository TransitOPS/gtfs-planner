defmodule GtfsPlanner.Repo.Migrations.CreateLidarScanUploads do
  use Ecto.Migration

  def change do
    create table(:lidar_scan_uploads, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :organization_id, references(:organizations, type: :binary_id, on_delete: :delete_all),
        null: false

      add :gtfs_version_id, references(:gtfs_versions, type: :binary_id, on_delete: :nilify_all)
      add :stop_id, references(:stops, type: :binary_id, on_delete: :nilify_all)
      add :station_stop_id, :string, null: false
      add :uploaded_by_user_id, references(:users, type: :binary_id, on_delete: :nilify_all)

      add :scan_name, :string, null: false
      add :byte_size, :bigint, null: false
      add :object_key, :string, null: false
      add :status, :string, null: false
      add :completed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:lidar_scan_uploads, [:organization_id])
    create index(:lidar_scan_uploads, [:gtfs_version_id])
    create index(:lidar_scan_uploads, [:stop_id])

    create constraint(:lidar_scan_uploads, :lidar_scan_uploads_status_ck,
             check: "status IN ('pending', 'completed')"
           )

    create constraint(:lidar_scan_uploads, :lidar_scan_uploads_byte_size_positive_ck,
             check: "byte_size > 0"
           )
  end
end
