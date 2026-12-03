defmodule GtfsPlanner.Storage.S3PresignerTest do
  use ExUnit.Case, async: true

  alias GtfsPlanner.Storage.S3Presigner

  describe "presign_url/4" do
    test "matches the AWS S3 SigV4 query string documentation example" do
      config = %{
        bucket_url: "https://examplebucket.s3.amazonaws.com",
        region: "us-east-1",
        access_key_id: "AKIAIOSFODNN7EXAMPLE",
        secret_access_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
      }

      url =
        S3Presigner.presign_url(config, :get, "test.txt",
          datetime: ~U[2013-05-24 00:00:00Z],
          expires_in: 86_400
        )

      assert String.starts_with?(url, "https://examplebucket.s3.amazonaws.com/test.txt?")

      assert String.ends_with?(
               url,
               "X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
             )
    end

    test "signs a PUT URL with content-length, content-type, host, service s3, and 86400s expiry" do
      config = %{
        bucket_url: "https://archives-bucket.example/",
        region: "auto",
        access_key_id: "EXAMPLEKEY",
        secret_access_key: "EXAMPLESECRET"
      }

      object_key =
        "org/0b9d1f2e-5c4a-4e7b-8d6f-1a2b3c4d5e6f/versions/7c8d9e0f-1a2b-4c3d-8e9f-0a1b2c3d4e5f/stations/3e4f5a6b-7c8d-4e9f-a0b1-c2d3e4f5a6b7/archives/6f1c2a4e-8b0d-4c3e-9a57-2d1e0f4b7c11.zip"

      url =
        S3Presigner.presign_url(config, :put, object_key,
          datetime: ~U[2026-12-03 15:04:05.987654Z],
          headers: [
            {"Content-Type", "application/zip"},
            {"Content-Length", "23456789"}
          ]
        )

      assert String.starts_with?(url, "https://archives-bucket.example/#{object_key}?")

      uri = URI.parse(url)
      assert uri.query =~ "X-Amz-SignedHeaders=content-length%3Bcontent-type%3Bhost"
      assert uri.query =~ "X-Amz-Expires=86400"

      params = URI.decode_query(uri.query)
      assert params["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256"
      assert params["X-Amz-Credential"] == "EXAMPLEKEY/20261203/auto/s3/aws4_request"
      assert params["X-Amz-Date"] == "20261203T150405Z"
      assert params["X-Amz-Expires"] == "86400"
      assert params["X-Amz-SignedHeaders"] == "content-length;content-type;host"
      assert params["X-Amz-Signature"] =~ ~r/\A[0-9a-f]{64}\z/
    end

    test "defaults datetime, expires_in, and headers while signing host" do
      config = %{
        bucket_url: "https://archives-bucket.example",
        region: "us-east-1",
        access_key_id: "EXAMPLEKEY",
        secret_access_key: "EXAMPLESECRET"
      }

      url = S3Presigner.presign_url(config, :get, "archives/test.zip")
      params = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["X-Amz-Expires"] == "86400"
      assert params["X-Amz-SignedHeaders"] == "host"
      assert params["X-Amz-Date"] =~ ~r/\A\d{8}T\d{6}Z\z/
      assert params["X-Amz-Signature"] =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  describe "load_env/1" do
    test "loads all four variables and strips a trailing slash from bucket_url" do
      env = %{
        "STATION_ARCHIVE_S3_BUCKET_URL" => "https://archives-bucket.example///",
        "STATION_ARCHIVE_S3_REGION" => "auto",
        "STATION_ARCHIVE_S3_ACCESS_KEY_ID" => "key-id",
        "STATION_ARCHIVE_S3_SECRET_ACCESS_KEY" => "secret-key"
      }

      assert {:ok, config} = S3Presigner.load_env(env)
      assert Keyword.fetch!(config, :bucket_url) == "https://archives-bucket.example"
      assert Keyword.fetch!(config, :region) == "auto"
      assert Keyword.fetch!(config, :access_key_id) == "key-id"
      assert Keyword.fetch!(config, :secret_access_key) == "secret-key"
    end

    test "returns :error when any variable is missing or blank" do
      complete = %{
        "STATION_ARCHIVE_S3_BUCKET_URL" => "https://archives-bucket.example",
        "STATION_ARCHIVE_S3_REGION" => "auto",
        "STATION_ARCHIVE_S3_ACCESS_KEY_ID" => "key-id",
        "STATION_ARCHIVE_S3_SECRET_ACCESS_KEY" => "secret-key"
      }

      for key <- Map.keys(complete) do
        assert :error == S3Presigner.load_env(Map.delete(complete, key))
        assert :error == S3Presigner.load_env(Map.put(complete, key, ""))
        assert :error == S3Presigner.load_env(Map.put(complete, key, "   "))
      end
    end
  end
end
