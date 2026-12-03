defmodule GtfsPlanner.Storage.S3Presigner do
  @moduledoc """
  Generates AWS Signature Version 4 presigned URLs for private object storage
  over the installed `Req.Utils.aws_sigv4_url/1` helper and loads the optional
  `STATION_ARCHIVE_S3_*` runtime settings.
  """

  @default_expires_in 86_400

  @env_keys [
    bucket_url: "STATION_ARCHIVE_S3_BUCKET_URL",
    region: "STATION_ARCHIVE_S3_REGION",
    access_key_id: "STATION_ARCHIVE_S3_ACCESS_KEY_ID",
    secret_access_key: "STATION_ARCHIVE_S3_SECRET_ACCESS_KEY"
  ]

  @type config :: %{
          bucket_url: String.t(),
          region: String.t(),
          access_key_id: String.t(),
          secret_access_key: String.t()
        }

  @doc """
  Signs an S3-compatible presigned URL for `method` and `object_key`.

  `datetime` defaults to `DateTime.utc_now/0`, `expires_in` to 86400 seconds,
  and `headers` to `[]`; the `host` header is always signed.
  """
  @spec presign_url(
          config :: config(),
          method :: :get | :put,
          object_key :: String.t(),
          opts :: [
            datetime: DateTime.t(),
            expires_in: pos_integer(),
            headers: [{String.t(), String.t()}]
          ]
        ) :: String.t()
  def presign_url(
        %{
          bucket_url: bucket_url,
          region: region,
          access_key_id: access_key_id,
          secret_access_key: secret_access_key
        },
        method,
        object_key,
        opts \\ []
      )
      when method in [:get, :put] and is_binary(object_key) and is_list(opts) do
    datetime = Keyword.get_lazy(opts, :datetime, &DateTime.utc_now/0)
    expires_in = Keyword.get(opts, :expires_in, @default_expires_in)
    headers = opts |> Keyword.get(:headers, []) |> reject_host_header()

    url = "#{String.trim_trailing(bucket_url, "/")}/#{String.trim_leading(object_key, "/")}"

    Req.Utils.aws_sigv4_url(
      access_key_id: access_key_id,
      secret_access_key: secret_access_key,
      region: region,
      service: :s3,
      datetime: datetime,
      method: method,
      url: url,
      expires: expires_in,
      headers: headers
    )
    |> URI.to_string()
  end

  @doc """
  Reads the four `STATION_ARCHIVE_S3_*` environment variables from `env`.

  Returns `{:ok, keyword_config}` with any trailing `/` stripped from
  `bucket_url` only when all four values are present and non-empty; otherwise
  returns `:error`.
  """
  @spec load_env(map()) :: {:ok, keyword()} | :error
  def load_env(env) when is_map(env) do
    @env_keys
    |> Enum.reduce_while({:ok, []}, fn {key, variable}, {:ok, acc} ->
      case normalize_setting(key, Map.get(env, variable)) do
        {:ok, value} -> {:cont, {:ok, [{key, value} | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      :error -> :error
    end
  end

  @doc """
  Returns the validated `:station_archive_s3` application configuration as a map, or
  `{:error, :service_unavailable}` when any required setting is missing.
  """
  @spec current_config() :: {:ok, config()} | {:error, :service_unavailable}
  def current_config do
    Application.get_env(:gtfs_planner, :station_archive_s3)
    |> normalize_config()
  end

  defp normalize_config(config) when is_list(config) do
    if Keyword.keyword?(config) do
      config |> Map.new() |> normalize_config()
    else
      {:error, :service_unavailable}
    end
  end

  defp normalize_config(config) when is_map(config) do
    with {:ok, bucket_url} <- normalize_setting(:bucket_url, Map.get(config, :bucket_url)),
         {:ok, region} <- normalize_setting(:region, Map.get(config, :region)),
         {:ok, access_key_id} <-
           normalize_setting(:access_key_id, Map.get(config, :access_key_id)),
         {:ok, secret_access_key} <-
           normalize_setting(:secret_access_key, Map.get(config, :secret_access_key)) do
      {:ok,
       %{
         bucket_url: bucket_url,
         region: region,
         access_key_id: access_key_id,
         secret_access_key: secret_access_key
       }}
    else
      :error -> {:error, :service_unavailable}
    end
  end

  defp normalize_config(_), do: {:error, :service_unavailable}

  defp normalize_setting(:bucket_url, value) when is_binary(value) do
    value
    |> String.trim()
    |> String.trim_trailing("/")
    |> case do
      "" -> :error
      normalized -> {:ok, normalized}
    end
  end

  defp normalize_setting(_key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> :error
      normalized -> {:ok, normalized}
    end
  end

  defp normalize_setting(_key, _value), do: :error

  defp reject_host_header(headers) do
    Enum.reject(headers, fn {name, _value} ->
      name |> to_string() |> String.downcase(:ascii) == "host"
    end)
  end
end
