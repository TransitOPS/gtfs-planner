defmodule GtfsPlannerWeb.Api.V1.StationUploadControllerTest do
  use GtfsPlannerWeb.ConnCase, async: false

  import GtfsPlanner.AccountsFixtures
  import GtfsPlanner.GtfsFixtures
  import GtfsPlanner.OrganizationsFixtures
  import GtfsPlanner.VersionsFixtures

  alias GtfsPlanner.Accounts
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

    %{
      user: user,
      org: org,
      version: version,
      station: station,
      membership: membership
    }
  end

  describe "presign and complete happy path" do
    test "presigns a new archive (201), repeats presign (200), completes (200), and returns upload null after complete",
         %{conn: conn, user: user, org: org, version: version, station: station} do
      archive_id = Ecto.UUID.generate()

      payload = %{
        "id" => archive_id,
        "archive_name" => "Central outbound elevator",
        "byte_size" => 23_456_789
      }

      expected_key =
        "org/#{org.id}/versions/#{version.id}/stations/#{station.id}/archives/#{archive_id}.zip"

      presign_conn =
        conn
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), payload)

      assert %{"data" => data} = json_response(presign_conn, 201)

      assert Map.keys(data) |> Enum.sort() == [
               "archive_name",
               "byte_size",
               "completed_at",
               "id",
               "object_key",
               "station_stop_id",
               "status",
               "upload"
             ]

      assert data["id"] == archive_id
      assert data["status"] == "pending"
      assert data["archive_name"] == "Central outbound elevator"
      assert data["byte_size"] == 23_456_789
      assert data["station_stop_id"] == "place-cntsq"
      assert data["object_key"] == expected_key
      assert data["completed_at"] == nil

      assert %{
               "method" => "PUT",
               "url" => url,
               "headers" => %{
                 "Content-Type" => "application/zip",
                 "Content-Length" => "23456789"
               },
               "expires_at" => expires_at
             } = data["upload"]

      assert Map.keys(data["upload"]) |> Enum.sort() == ["expires_at", "headers", "method", "url"]

      assert Map.keys(data["upload"]["headers"]) |> Enum.sort() == [
               "Content-Length",
               "Content-Type"
             ]

      assert String.starts_with?(url, "https://archives-bucket.example/#{expected_key}?")

      uri = URI.parse(url)
      assert uri.query =~ "X-Amz-SignedHeaders=content-length%3Bcontent-type%3Bhost"
      assert uri.query =~ "X-Amz-Expires=86400"

      params = URI.decode_query(uri.query)
      assert params["X-Amz-Date"] =~ ~r/\A\d{8}T\d{6}Z\z/
      {:ok, signed_dt, 0} = parse_amz_date(params["X-Amz-Date"])
      assert expires_at == signed_dt |> DateTime.add(86_400, :second) |> DateTime.to_iso8601()

      row = Repo.get!(StationArchiveUpload, archive_id)
      assert row.uploaded_by_user_id == user.id
      assert Repo.aggregate(StationArchiveUpload, :count) == 1

      # Repeat presign returns 200 with same object_key, stored archive_name, and fresh upload.
      repeat_conn =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => archive_id,
          "archive_name" => "Different name ignored on repeat",
          "byte_size" => 23_456_789
        })

      assert %{"data" => repeat_data} = json_response(repeat_conn, 200)
      assert repeat_data["id"] == archive_id
      assert repeat_data["status"] == "pending"
      assert repeat_data["archive_name"] == "Central outbound elevator"
      assert repeat_data["object_key"] == expected_key
      assert is_map(repeat_data["upload"])
      assert Repo.aggregate(StationArchiveUpload, :count) == 1

      # Complete succeeds even if :station_archive_s3 is absent.
      Application.delete_env(:gtfs_planner, :station_archive_s3)

      complete_conn =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(complete_url(version.id, station.id, archive_id))

      assert %{"data" => completed_data} = json_response(complete_conn, 200)
      assert completed_data["id"] == archive_id
      assert completed_data["status"] == "completed"
      assert completed_data["archive_name"] == "Central outbound elevator"
      assert completed_data["byte_size"] == 23_456_789
      assert completed_data["station_stop_id"] == "place-cntsq"
      assert completed_data["object_key"] == expected_key
      assert completed_data["upload"] == nil
      assert completed_data["completed_at"] =~ ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/

      # Repeat complete returns the exact same record unchanged.
      repeat_complete_conn =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(complete_url(version.id, station.id, archive_id))

      assert %{"data" => ^completed_data} = json_response(repeat_complete_conn, 200)

      # Presign after complete (with storage configured) returns 200 with upload: null.
      Application.put_env(:gtfs_planner, :station_archive_s3, @valid_station_archive_s3)

      presign_after_complete_conn =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), payload)

      assert %{"data" => ^completed_data} = json_response(presign_after_complete_conn, 200)
    end
  end

  describe "refusal matrix and ordering" do
    test "refuses unauthenticated, multi-org without header, and non-editor callers", %{
      conn: conn,
      user: user,
      org: org,
      version: version,
      station: station,
      membership: membership
    } do
      archive_id = Ecto.UUID.generate()
      payload = %{"id" => archive_id, "archive_name" => "Test", "byte_size" => 100}

      # 1. Missing token -> 401 unauthorized
      unauth_presign = post(conn, presign_url(version.id, station.id), payload)
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(unauth_presign, 401)

      unauth_complete = post(build_conn(), complete_url(version.id, station.id, archive_id))
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(unauth_complete, 401)

      # 2. Multi-org member without X-Organization-Id -> 403 organization_required
      second_org = organization_fixture()

      {:ok, _} =
        Accounts.create_user_org_membership(%{
          user_id: user.id,
          organization_id: second_org.id,
          roles: ["pathways_studio_editor"]
        })

      no_org_presign =
        build_conn()
        |> authed_conn(user, nil)
        |> post(presign_url(version.id, station.id), payload)

      assert %{"error" => %{"code" => "organization_required"}} =
               json_response(no_org_presign, 403)

      no_org_complete =
        build_conn()
        |> authed_conn(user, nil)
        |> post(complete_url(version.id, station.id, archive_id))

      assert %{"error" => %{"code" => "organization_required"}} =
               json_response(no_org_complete, 403)

      # 3. Non-editor member -> 403 forbidden
      {:ok, _} = membership |> Ecto.Changeset.change(%{roles: []}) |> Repo.update()

      forbidden_presign =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), payload)

      assert %{"error" => %{"code" => "forbidden"}} = json_response(forbidden_presign, 403)

      forbidden_complete =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(complete_url(version.id, station.id, archive_id))

      assert %{"error" => %{"code" => "forbidden"}} = json_response(forbidden_complete, 403)

      assert Repo.aggregate(StationArchiveUpload, :count) == 0
    end

    test "refuses malformed UUIDs (400) before scope lookup (404), and unknown/child/other-org stops (404)",
         %{user: user, org: org, version: version, station: station} do
      valid_payload = %{
        "id" => Ecto.UUID.generate(),
        "archive_name" => "Test",
        "byte_size" => 100
      }

      # Malformed version_id, station_id, or id -> 400 bad_request
      for {v_id, s_id, body} <- [
            {"not-a-uuid", station.id, valid_payload},
            {version.id, "not-a-uuid", valid_payload},
            {version.id, station.id, Map.put(valid_payload, "id", "not-a-uuid")},
            {version.id, station.id, Map.delete(valid_payload, "id")},
            # Unknown scope + invalid body id must still return 400 before scope lookup
            {Ecto.UUID.generate(), Ecto.UUID.generate(),
             Map.put(valid_payload, "id", "not-a-uuid")}
          ] do
        resp =
          build_conn()
          |> authed_conn(user, org.id)
          |> post(presign_url(v_id, s_id), body)

        assert %{"error" => %{"code" => "bad_request"}} = json_response(resp, 400)
      end

      for {v_id, s_id, id} <- [
            {"not-a-uuid", station.id, Ecto.UUID.generate()},
            {version.id, "not-a-uuid", Ecto.UUID.generate()},
            {version.id, station.id, "not-a-uuid"},
            {Ecto.UUID.generate(), Ecto.UUID.generate(), "not-a-uuid"}
          ] do
        resp =
          build_conn()
          |> authed_conn(user, org.id)
          |> post(complete_url(v_id, s_id, id))

        assert %{"error" => %{"code" => "bad_request"}} = json_response(resp, 400)
      end

      # Child stop (not a station) -> 404
      child_stop =
        stop_fixture(org.id, version.id, %{
          location_type: 0,
          parent_station: station.stop_id
        })

      # Another organization's station -> 404
      other_org = organization_fixture()
      other_version = gtfs_version_fixture(other_org.id)

      other_station =
        stop_fixture(other_org.id, other_version.id, %{location_type: 1, parent_station: nil})

      for {v_id, s_id} <- [
            {version.id, child_stop.id},
            {other_version.id, other_station.id},
            {version.id, Ecto.UUID.generate()},
            {Ecto.UUID.generate(), station.id}
          ] do
        presign_resp =
          build_conn()
          |> authed_conn(user, org.id)
          |> post(presign_url(v_id, s_id), valid_payload)

        assert %{"error" => %{"code" => "not_found"}} = json_response(presign_resp, 404)

        complete_resp =
          build_conn()
          |> authed_conn(user, org.id)
          |> post(complete_url(v_id, s_id, Ecto.UUID.generate()))

        assert %{"error" => %{"code" => "not_found"}} = json_response(complete_resp, 404)
      end

      assert Repo.aggregate(StationArchiveUpload, :count) == 0
    end

    test "enforces validation (422) -> size limit (413) -> storage config (503) -> conflict (409) in order",
         %{user: user, org: org, version: version, station: station} do
      # Validation error (422) beats size limit and missing storage
      Application.delete_env(:gtfs_planner, :station_archive_s3)

      for invalid <- [
            %{
              "id" => Ecto.UUID.generate(),
              "archive_name" => "   ",
              "byte_size" => 2_147_483_649
            },
            %{
              "id" => Ecto.UUID.generate(),
              "archive_name" => String.duplicate("x", 201),
              "byte_size" => 100
            },
            %{"id" => Ecto.UUID.generate(), "archive_name" => nil, "byte_size" => 100},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid", "byte_size" => 0},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid", "byte_size" => "100"},
            %{"id" => Ecto.UUID.generate(), "archive_name" => "Valid"}
          ] do
        resp =
          build_conn()
          |> authed_conn(user, org.id)
          |> post(presign_url(version.id, station.id), invalid)

        assert %{"error" => %{"code" => "validation_error"}} = json_response(resp, 422)
      end

      # 413 payload_too_large beats 503 service_unavailable
      too_large_resp =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => Ecto.UUID.generate(),
          "archive_name" => "Over 2 GiB",
          "byte_size" => 2_147_483_649
        })

      assert %{"error" => %{"code" => "payload_too_large"}} = json_response(too_large_resp, 413)

      # 503 service_unavailable when any storage setting is missing
      missing_s3_resp =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => Ecto.UUID.generate(),
          "archive_name" => "No storage",
          "byte_size" => 100
        })

      assert %{"error" => %{"code" => "service_unavailable"}} =
               json_response(missing_s3_resp, 503)

      Application.put_env(
        :gtfs_planner,
        :station_archive_s3,
        Keyword.delete(@valid_station_archive_s3, :region)
      )

      partial_s3_resp =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => Ecto.UUID.generate(),
          "archive_name" => "Partial storage",
          "byte_size" => 100
        })

      assert %{"error" => %{"code" => "service_unavailable"}} =
               json_response(partial_s3_resp, 503)

      assert Repo.aggregate(StationArchiveUpload, :count) == 0

      # Exact 2 GiB limit is accepted when storage is configured.
      Application.put_env(:gtfs_planner, :station_archive_s3, @valid_station_archive_s3)
      max_id = Ecto.UUID.generate()

      max_ok_resp =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => max_id,
          "archive_name" => "Exact 2 GiB",
          "byte_size" => 2_147_483_648
        })

      assert %{"data" => %{"id" => ^max_id, "byte_size" => 2_147_483_648}} =
               json_response(max_ok_resp, 201)

      # 503 beats 409 when storage is missing on a conflicting id
      Application.delete_env(:gtfs_planner, :station_archive_s3)

      s3_before_conflict =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => max_id,
          "archive_name" => "Exact 2 GiB",
          "byte_size" => 999
        })

      assert %{"error" => %{"code" => "service_unavailable"}} =
               json_response(s3_before_conflict, 503)

      # 409 id_conflict when byte_size or scope differs
      Application.put_env(:gtfs_planner, :station_archive_s3, @valid_station_archive_s3)

      size_conflict =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, station.id), %{
          "id" => max_id,
          "archive_name" => "Exact 2 GiB",
          "byte_size" => 999
        })

      assert %{"error" => %{"code" => "id_conflict"}} = json_response(size_conflict, 409)

      other_station = stop_fixture(org.id, version.id, %{location_type: 1, parent_station: nil})

      station_conflict =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(presign_url(version.id, other_station.id), %{
          "id" => max_id,
          "archive_name" => "Other station",
          "byte_size" => 2_147_483_648
        })

      assert %{"error" => %{"code" => "id_conflict"}} = json_response(station_conflict, 409)

      # Complete on other station (outside row's scope) -> 404 not_found, row unchanged
      complete_other_station =
        build_conn()
        |> authed_conn(user, org.id)
        |> post(complete_url(version.id, other_station.id, max_id))

      assert %{"error" => %{"code" => "not_found"}} = json_response(complete_other_station, 404)

      reloaded = Repo.get!(StationArchiveUpload, max_id)
      assert reloaded.byte_size == 2_147_483_648
      assert reloaded.stop_id == station.id
      assert reloaded.status == "pending"
    end
  end

  defp authed_conn(conn, user, org_id) do
    token = Accounts.generate_api_session_token(user)

    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")

    if org_id do
      put_req_header(conn, "x-organization-id", org_id)
    else
      conn
    end
  end

  defp presign_url(version_id, station_id) do
    "/api/v1/versions/#{version_id}/stations/#{station_id}/station-uploads/presign"
  end

  defp complete_url(version_id, station_id, id) do
    "/api/v1/versions/#{version_id}/stations/#{station_id}/station-uploads/#{id}/complete"
  end

  defp parse_amz_date(
         <<y::binary-4, m::binary-2, d::binary-2, "T", hh::binary-2, mm::binary-2, ss::binary-2,
           "Z">>
       ) do
    DateTime.from_iso8601("#{y}-#{m}-#{d}T#{hh}:#{mm}:#{ss}Z")
  end
end
