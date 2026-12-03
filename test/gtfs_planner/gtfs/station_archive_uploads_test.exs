defmodule GtfsPlanner.Gtfs.StationArchiveUploadsTest do
  use GtfsPlanner.DataCase, async: false

  import GtfsPlanner.AccountsFixtures
  import GtfsPlanner.GtfsFixtures
  import GtfsPlanner.OrganizationsFixtures
  import GtfsPlanner.VersionsFixtures

  alias GtfsPlanner.Accounts
  alias GtfsPlanner.Gtfs
  alias GtfsPlanner.Gtfs.StationArchiveUpload
  alias GtfsPlanner.Repo

  @valid_station_archive_s3 [
    bucket_url: "https://archives-bucket.example",
    region: "auto",
    access_key_id: "EXAMPLEKEY",
    secret_access_key: "EXAMPLESECRET"
  ]

  setup_all do
    previous = Application.get_env(:gtfs_planner, :station_archive_s3)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:gtfs_planner, :station_archive_s3),
        else: Application.put_env(:gtfs_planner, :station_archive_s3, previous)
    end)

    :ok
  end

  setup do
    Application.put_env(:gtfs_planner, :station_archive_s3, @valid_station_archive_s3)

    user = user_fixture()
    org = organization_fixture()
    version = gtfs_version_fixture(org.id)

    station =
      stop_fixture(org.id, version.id, %{
        stop_id: "place-cntsq",
        location_type: 1,
        parent_station: nil
      })

    {:ok, membership} =
      Accounts.create_user_org_membership(%{
        user_id: user.id,
        organization_id: org.id,
        roles: ["pathways_studio_editor"]
      })

    {:ok, scope} = Gtfs.resolve_station_journal_scope(org.id, version.id, station.id, user.id)

    %{
      user: user,
      org: org,
      version: version,
      station: station,
      membership: membership,
      scope: scope
    }
  end

  describe "presign_station_archive_upload/3 and complete_station_archive_upload/2 lifecycle" do
    test "creates a pending row, signs a 24h PUT URL, repeats idempotently, and completes", %{
      user: user,
      org: org,
      version: version,
      station: station,
      scope: scope
    } do
      archive_id = Ecto.UUID.generate()
      signed_at = ~U[2026-12-03 15:04:05.999999Z]

      attrs = %{
        "id" => archive_id,
        "archive_name" => "  Central outbound elevator  ",
        "byte_size" => 23_456_789
      }

      assert {:ok, {:created, upload, upload_spec}} =
               Gtfs.presign_station_archive_upload(scope, attrs, datetime: signed_at)

      expected_key =
        "org/#{org.id}/versions/#{version.id}/stations/#{station.id}/archives/#{archive_id}.zip"

      assert upload.id == archive_id
      assert upload.organization_id == org.id
      assert upload.gtfs_version_id == version.id
      assert upload.stop_id == station.id
      assert upload.station_stop_id == "place-cntsq"
      assert upload.uploaded_by_user_id == user.id
      assert upload.archive_name == "Central outbound elevator"
      assert upload.byte_size == 23_456_789
      assert upload.object_key == expected_key
      assert upload.status == "pending"
      assert upload.completed_at == nil

      assert upload_spec.method == "PUT"

      assert upload_spec.headers == %{
               "Content-Type" => "application/zip",
               "Content-Length" => "23456789"
             }

      assert upload_spec.expires_at == "2026-12-04T15:04:05Z"

      assert String.starts_with?(
               upload_spec.url,
               "https://archives-bucket.example/#{expected_key}?"
             )

      assert upload_spec.url =~ "X-Amz-SignedHeaders=content-length%3Bcontent-type%3Bhost"
      assert upload_spec.url =~ "X-Amz-Expires=86400"

      # Repeat presign with a different archive_name returns stored archive_name and a new URL.
      later = ~U[2026-12-03 16:00:00Z]

      assert {:ok, {:existing, existing, repeat_spec}} =
               Gtfs.presign_station_archive_upload(
                 scope,
                 %{
                   "id" => archive_id,
                   "archive_name" => "Ignored rename",
                   "byte_size" => 23_456_789
                 },
                 datetime: later
               )

      assert existing.id == archive_id
      assert existing.archive_name == "Central outbound elevator"
      assert existing.object_key == expected_key
      assert repeat_spec.expires_at == "2026-12-04T16:00:00Z"
      refute repeat_spec.url == upload_spec.url
      assert Repo.aggregate(StationArchiveUpload, :count) == 1

      # Complete moves pending -> completed with completed_at; repeat is unchanged.
      assert {:ok, completed} = Gtfs.complete_station_archive_upload(scope, archive_id)
      assert completed.status == "completed"
      assert %DateTime{} = completed.completed_at

      assert {:ok, completed_again} = Gtfs.complete_station_archive_upload(scope, archive_id)
      assert completed_again.completed_at == completed.completed_at

      # Presign after complete returns existing completed record with upload: nil.
      assert {:ok, {:existing, after_complete, nil}} =
               Gtfs.presign_station_archive_upload(scope, attrs, datetime: later)

      assert after_complete.status == "completed"
      assert after_complete.completed_at == completed.completed_at
    end
  end

  describe "authorization inside transaction" do
    test "refuses presign and complete when editor role is revoked", %{
      scope: scope,
      membership: membership
    } do
      archive_id = Ecto.UUID.generate()

      assert {:ok, {:created, _upload, _spec}} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => archive_id,
                 "archive_name" => "Before revoke",
                 "byte_size" => 1024
               })

      {:ok, _} = membership |> Ecto.Changeset.change(%{roles: []}) |> Repo.update()

      new_id = Ecto.UUID.generate()

      assert {:error, :forbidden} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => new_id,
                 "archive_name" => "After revoke",
                 "byte_size" => 1024
               })

      assert Repo.get(StationArchiveUpload, new_id) == nil

      assert {:error, :forbidden} = Gtfs.complete_station_archive_upload(scope, archive_id)
      assert Repo.get!(StationArchiveUpload, archive_id).status == "pending"
    end
  end

  describe "validation, size limit, storage config, and conflicts" do
    test "enforces validation, 2 GiB limit, and storage settings without inserting", %{
      scope: scope
    } do
      assert {:error, :bad_request} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => "not-a-uuid",
                 "archive_name" => "Test",
                 "byte_size" => 100
               })

      for invalid <- [
            %{"id" => Ecto.UUID.generate(), "archive_name" => "   ", "byte_size" => 100},
            %{
              "id" => Ecto.UUID.generate(),
              "archive_name" => String.duplicate("a", 201),
              "byte_size" => 100
            },
            %{"id" => Ecto.UUID.generate(), "archive_name" => 123, "byte_size" => 100},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid", "byte_size" => 0},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid", "byte_size" => -1},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid", "byte_size" => "100"}
          ] do
        assert {:error, :validation_error} = Gtfs.presign_station_archive_upload(scope, invalid)
      end

      assert {:error, :payload_too_large} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => Ecto.UUID.generate(),
                 "archive_name" => "Too big",
                 "byte_size" => 2_147_483_649
               })

      assert Repo.aggregate(StationArchiveUpload, :count) == 0

      exact_max_id = Ecto.UUID.generate()

      assert {:ok, {:created, max_upload, _spec}} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => exact_max_id,
                 "archive_name" => String.duplicate("a", 200),
                 "byte_size" => 2_147_483_648
               })

      assert max_upload.byte_size == 2_147_483_648

      Application.delete_env(:gtfs_planner, :station_archive_s3)
      missing_cfg_id = Ecto.UUID.generate()

      assert {:error, :service_unavailable} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => missing_cfg_id,
                 "archive_name" => "No S3",
                 "byte_size" => 100
               })

      assert Repo.get(StationArchiveUpload, missing_cfg_id) == nil
    end

    test "returns id_conflict across org, version, station, or byte_size mismatch", %{
      user: user,
      org: org,
      version: version,
      scope: scope
    } do
      archive_id = Ecto.UUID.generate()

      assert {:ok, {:created, original, _spec}} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => archive_id,
                 "archive_name" => "Original",
                 "byte_size" => 1000
               })

      # Different byte_size in same scope
      assert {:error, :id_conflict} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => archive_id,
                 "archive_name" => "Original",
                 "byte_size" => 2000
               })

      # Different station in same version
      other_station = stop_fixture(org.id, version.id, %{location_type: 1, parent_station: nil})

      {:ok, other_station_scope} =
        Gtfs.resolve_station_journal_scope(org.id, version.id, other_station.id, user.id)

      assert {:error, :id_conflict} =
               Gtfs.presign_station_archive_upload(other_station_scope, %{
                 "id" => archive_id,
                 "archive_name" => "Other station",
                 "byte_size" => 1000
               })

      assert {:error, :not_found} =
               Gtfs.complete_station_archive_upload(other_station_scope, archive_id)

      # Different version in same org
      other_version = gtfs_version_fixture(org.id)

      other_version_station =
        stop_fixture(org.id, other_version.id, %{location_type: 1, parent_station: nil})

      {:ok, other_version_scope} =
        Gtfs.resolve_station_journal_scope(
          org.id,
          other_version.id,
          other_version_station.id,
          user.id
        )

      assert {:error, :id_conflict} =
               Gtfs.presign_station_archive_upload(other_version_scope, %{
                 "id" => archive_id,
                 "archive_name" => "Other version",
                 "byte_size" => 1000
               })

      assert {:error, :not_found} =
               Gtfs.complete_station_archive_upload(other_version_scope, archive_id)

      # Different organization
      other_org = organization_fixture()

      {:ok, _} =
        Accounts.create_user_org_membership(%{
          user_id: user.id,
          organization_id: other_org.id,
          roles: ["pathways_studio_editor"]
        })

      other_org_version = gtfs_version_fixture(other_org.id)

      other_org_station =
        stop_fixture(other_org.id, other_org_version.id, %{location_type: 1, parent_station: nil})

      {:ok, other_org_scope} =
        Gtfs.resolve_station_journal_scope(
          other_org.id,
          other_org_version.id,
          other_org_station.id,
          user.id
        )

      assert {:error, :id_conflict} =
               Gtfs.presign_station_archive_upload(other_org_scope, %{
                 "id" => archive_id,
                 "archive_name" => "Other org",
                 "byte_size" => 1000
               })

      assert {:error, :not_found} =
               Gtfs.complete_station_archive_upload(other_org_scope, archive_id)

      # Existing row is completely unchanged
      reloaded = Repo.get!(StationArchiveUpload, archive_id)
      assert reloaded.organization_id == original.organization_id
      assert reloaded.gtfs_version_id == original.gtfs_version_id
      assert reloaded.stop_id == original.stop_id
      assert reloaded.byte_size == original.byte_size
      assert reloaded.status == "pending"
    end
  end

  describe "foreign key delete rules" do
    test "deleting station nilifies stop_id, deleting version nilifies gtfs_version_id, deleting org cascades",
         %{org: org, version: version, station: station, scope: scope} do
      archive_id = Ecto.UUID.generate()

      assert {:ok, {:created, upload, _}} =
               Gtfs.presign_station_archive_upload(scope, %{
                 "id" => archive_id,
                 "archive_name" => "Delete survival test",
                 "byte_size" => 512
               })

      assert {:ok, _} = Gtfs.complete_station_archive_upload(scope, archive_id)

      # Deleting the station stop leaves stop_id null while keeping gtfs_version_id and metadata.
      Repo.delete!(station)

      after_stop_delete = Repo.get!(StationArchiveUpload, archive_id)
      assert after_stop_delete.stop_id == nil
      assert after_stop_delete.gtfs_version_id == version.id
      assert after_stop_delete.station_stop_id == "place-cntsq"
      assert after_stop_delete.object_key == upload.object_key
      assert after_stop_delete.status == "completed"

      # Deleting the version leaves gtfs_version_id null while keeping station_stop_id, object_key, and status.
      Repo.delete!(version)

      after_version_delete = Repo.get!(StationArchiveUpload, archive_id)
      assert after_version_delete.gtfs_version_id == nil
      assert after_version_delete.stop_id == nil
      assert after_version_delete.station_stop_id == "place-cntsq"
      assert after_version_delete.object_key == upload.object_key
      assert after_version_delete.status == "completed"

      # Deleting the organization cascades and removes its archive rows.
      Repo.delete!(org)

      assert Repo.get(StationArchiveUpload, archive_id) == nil
    end
  end
end
