import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/gtfs_planner start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.

if config_env() in [:dev, :test] and File.exists?(".env") do
  DotenvParser.load_file(".env")
end

if System.get_env("PHX_SERVER") do
  config :gtfs_planner, GtfsPlannerWeb.Endpoint, server: true
end

parse_positive_env = fn variable, default ->
  case System.get_env(variable) do
    nil ->
      default

    configured ->
      case Integer.parse(configured) do
        {value, ""} when value > 0 -> value
        _ -> raise "environment variable #{variable} must be a positive integer"
      end
  end
end

task_artifacts_path =
  case System.get_env("GTFS_TASK_ARTIFACTS_PATH") do
    path when is_binary(path) and byte_size(path) > 0 ->
      expanded_path = Path.expand(path)
      temporary_root = Path.expand(System.tmp_dir!())

      if config_env() == :prod and
           (expanded_path == temporary_root or
              String.starts_with?(expanded_path, temporary_root <> "/")) do
        raise "environment variable GTFS_TASK_ARTIFACTS_PATH must not point under the temporary directory"
      end

      expanded_path

    _ ->
      # Production must declare the mount explicitly; dev and test get a working
      # default so exports and diff reviews run without extra setup. The
      # directory is created here because storage readiness never creates it —
      # an absent root in production means the volume is not mounted.
      case config_env() do
        :test ->
          # Storage readiness never creates the root (an absent production root
          # means the volume is not mounted), so the test environment creates
          # its own throwaway root at boot, as :dev does — otherwise `mix run`
          # consumers such as the browser seed hit :artifact_storage_unavailable
          # on a fresh machine.
          test_root = Path.join(System.tmp_dir!(), "gtfs_planner_test_task_artifacts")
          File.mkdir_p!(test_root)
          test_root

        :dev ->
          default_path = Path.expand("../tmp/gtfs_task_artifacts", __DIR__)
          File.mkdir_p!(default_path)
          default_path

        _ ->
          nil
      end
  end

config :gtfs_planner, :gtfs_task_artifacts_path, task_artifacts_path

config :gtfs_planner,
       :gtfs_task_artifacts_max_run_bytes,
       parse_positive_env.("GTFS_TASK_ARTIFACTS_MAX_RUN_BYTES", 150 * 1024 * 1024)

config :gtfs_planner,
       :gtfs_task_artifacts_max_total_bytes,
       parse_positive_env.("GTFS_TASK_ARTIFACTS_MAX_TOTAL_BYTES", 1024 * 1024 * 1024)

config :gtfs_planner,
       :gtfs_task_artifacts_ttl_seconds,
       parse_positive_env.("GTFS_TASK_ARTIFACTS_TTL_SECONDS", 24 * 60 * 60)

config :gtfs_planner, GtfsPlannerWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

config :gtfs_planner,
       :gtfs_validator_path,
       System.get_env("GTFS_VALIDATOR_JAR") ||
         if(config_env() == :prod,
           do: "/opt/gtfs-validator/gtfs-validator-cli.jar",
           else: Path.expand("../priv/gtfs_validator/gtfs-validator-cli.jar", __DIR__)
         )

config :gtfs_planner,
       :java_path,
       System.get_env("JAVA_PATH") ||
         if(config_env() == :prod,
           do: "java",
           else: "/opt/homebrew/opt/openjdk@21/bin/java"
         )

config :gtfs_planner, :mail_domain, System.get_env("MAIL_DOMAIN") || "gtfsplanner.com"

if config_env() != :test do
  config :gtfs_planner,
         :uploads_path,
         System.get_env("UPLOADS_PATH") ||
           Path.join(:code.priv_dir(:gtfs_planner), "static/uploads")
end

config :gtfs_planner,
       :import_max_zip_uncompressed_bytes,
       (case Integer.parse(System.get_env("IMPORT_MAX_ZIP_UNCOMPRESSED_BYTES") || "") do
          {value, ""} when value > 0 -> value
          _ -> 500 * 1024 * 1024
        end)

case Integer.parse(System.get_env("IMPORT_MAX_ZIP_ENTRY_UNCOMPRESSED_BYTES") || "") do
  {value, ""} when value > 0 ->
    config :gtfs_planner, :import_max_zip_entry_uncompressed_bytes, value

  _ ->
    :ok
end

config :gtfs_planner,
       :geoapify_api_key,
       System.get_env("GEOAPIFY_API_KEY") ||
         if(config_env() == :prod,
           do: raise("environment variable GEOAPIFY_API_KEY is missing"),
           else: nil
         )

# Public feed publishing is optional. The six GTFS_PUBLISH_* settings are normalized
# once here, through their single owner, and stored for `GtfsPlanner.FeedPublishing.Config.current/0`.
# Test configuration is never replaced from here, so no ordinary run can reach a live
# bucket through ambient publishing secrets; `config/test.exs` owns the test value.
if config_env() != :test do
  config :gtfs_planner,
         :feed_publishing_config,
         GtfsPlanner.FeedPublishing.Config.load(System.get_env())
end

# Private station archive upload storage is optional. Only set :station_archive_s3
# outside the test environment when all four STATION_ARCHIVE_S3_* variables are
# present and non-empty so ambient `.env` credentials can never leak into tests
# and production boots cleanly without them.
if config_env() != :test do
  case GtfsPlanner.Storage.S3Presigner.load_env(System.get_env()) do
    {:ok, station_archive_s3} -> config :gtfs_planner, :station_archive_s3, station_archive_s3
    :error -> :ok
  end
end

if config_env() != :test do
  # OpenRouter has no production model default: OPENROUTER_MODEL selects one
  # explicit non-Sonnet model. Production refuses to boot without a key or with
  # a missing, Sonnet or automatic model; development keeps missing values so
  # the helper reports itself unavailable without stopping the app. Test
  # configuration is never replaced from here, so ordinary tests cannot pick up
  # live credentials or a live model from `.env`.
  openrouter_api_key =
    case System.get_env("OPENROUTER_API_KEY") do
      nil -> nil
      key -> String.trim(key)
    end

  openrouter_model =
    case System.get_env("OPENROUTER_MODEL") do
      nil -> nil
      model -> String.trim(model)
    end

  if config_env() == :prod and openrouter_api_key in [nil, ""] do
    raise "environment variable OPENROUTER_API_KEY is missing"
  end

  if config_env() == :prod do
    case GtfsPlanner.Agents.Model.validate_model(openrouter_model) do
      :ok ->
        :ok

      {:error, :missing_model} ->
        raise "environment variable OPENROUTER_MODEL is missing"

      {:error, :invalid_model} ->
        raise "environment variable OPENROUTER_MODEL must name an explicit non-Sonnet OpenRouter model"
    end
  end

  config :gtfs_planner, GtfsPlanner.Agents.Model, model: openrouter_model

  config :gtfs_planner, :openrouter_api_key, openrouter_api_key

  if config_env() == :prod do
    agent_limits =
      for {key, variable} <- [
            organization_daily_attempts: "AGENT_ORG_DAILY_ATTEMPTS",
            actor_daily_attempts: "AGENT_ACTOR_DAILY_ATTEMPTS"
          ] do
        value =
          case Integer.parse(System.get_env(variable) || "") do
            {number, ""} when number > 0 -> number
            _ -> raise "#{variable} must be a positive integer"
          end

        {key, value}
      end

    config :gtfs_planner, GtfsPlanner.Agents.UsageBudget, agent_limits
  end
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :gtfs_planner, GtfsPlanner.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6,
    # Increased timeouts for large GTFS imports (30+ files)
    timeout: 300_000,
    queue_target: 5_000,
    queue_interval: 30_000

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  # Configure origin checking for WebSocket connections
  # For local Docker development, set PHX_CHECK_ORIGIN=false
  # For production with specific origins, set PHX_CHECK_ORIGIN="//example.com,//www.example.com"
  check_origin =
    case System.get_env("PHX_CHECK_ORIGIN") do
      "false" -> false
      nil -> true
      origins -> String.split(origins, ",") |> Enum.map(&String.trim/1)
    end

  config :gtfs_planner, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :gtfs_planner, GtfsPlannerWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    check_origin: check_origin,
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :gtfs_planner, GtfsPlannerWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :gtfs_planner, GtfsPlannerWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer with AWS SES
  #
  # In production, emails are sent via AWS Simple Email Service (SES).
  # The API client is configured at compile-time in config/prod.exs with:
  # config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # Required environment variables:
  #   - AWS_REGION or AWS_SES_REGION: AWS region (e.g., us-east-1)
  #   - AWS_ACCESS_KEY_ID: IAM access key with SES permissions
  #   - AWS_SECRET_ACCESS_KEY: IAM secret key
  #
  # Optional:
  #   - AWS_SES_CONFIGURATION_SET: SES configuration set for tracking/analytics
  #
  # See https://hexdocs.pm/swoosh/Swoosh.Adapters.AmazonSES.html for details.

  ses_region = System.get_env("AWS_SES_REGION") || System.get_env("AWS_REGION")
  ses_access_key = System.get_env("AWS_ACCESS_KEY_ID")
  ses_secret_key = System.get_env("AWS_SECRET_ACCESS_KEY")

  missing_ses_settings =
    [
      if(is_nil(ses_region), do: "AWS_SES_REGION", else: nil),
      if(is_nil(ses_region), do: "AWS_REGION", else: nil),
      if(is_nil(ses_access_key), do: "AWS_ACCESS_KEY_ID", else: nil),
      if(is_nil(ses_secret_key), do: "AWS_SECRET_ACCESS_KEY", else: nil)
    ]
    |> Enum.reject(&is_nil/1)

  if missing_ses_settings != [] do
    raise "Missing SES configuration: #{Enum.join(missing_ses_settings, ", ")}"
  end

  ses_config = [
    adapter: Swoosh.Adapters.AmazonSES,
    region: ses_region,
    access_key: ses_access_key,
    secret: ses_secret_key
  ]

  # Add configuration set if provided
  ses_config =
    case System.get_env("AWS_SES_CONFIGURATION_SET") do
      nil -> ses_config
      config_set -> Keyword.put(ses_config, :configuration_set_name, config_set)
    end

  config :gtfs_planner, GtfsPlanner.Mailer, ses_config
end
