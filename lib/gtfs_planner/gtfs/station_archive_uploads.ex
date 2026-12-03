defmodule GtfsPlanner.Gtfs.StationArchiveUploads do
  @moduledoc """
  Editor-scoped station archive upload presigning and completion.
  """

  import Ecto.Query

  alias GtfsPlanner.Authorization
  alias GtfsPlanner.Gtfs.StationArchiveUpload
  alias GtfsPlanner.Gtfs.StationJournal.Scope
  alias GtfsPlanner.Repo
  alias GtfsPlanner.Storage.S3Presigner

  @max_archive_name_length 200
  @max_upload_bytes 2_147_483_648
  @presign_expires_in 86_400
  @upload_content_type "application/zip"

  @type upload_spec :: %{
          method: String.t(),
          url: String.t(),
          headers: %{String.t() => String.t()},
          expires_at: String.t()
        }

  @type presign_result ::
          {:ok, {:created | :existing, StationArchiveUpload.t(), upload_spec() | nil}}
          | {:error,
             :bad_request
             | :validation_error
             | :payload_too_large
             | :service_unavailable
             | :forbidden
             | :id_conflict}

  @type complete_result ::
          {:ok, StationArchiveUpload.t()}
          | {:error, :bad_request | :forbidden | :not_found}

  @doc """
  Creates or reuses a station archive upload record in `scope` and returns a
  24-hour presigned PUT specification while the upload is pending.
  """
  @spec presign(Scope.t(), map(), keyword()) :: presign_result()
  def presign(%Scope{} = scope, attrs, opts \\ []) when is_map(attrs) and is_list(opts) do
    with {:ok, id} <- cast_uuid(fetch_attr(attrs, :id)),
         {:ok, archive_name} <- validate_archive_name(fetch_attr(attrs, :archive_name)),
         {:ok, byte_size} <- validate_byte_size(fetch_attr(attrs, :byte_size)),
         :ok <- validate_max_size(byte_size),
         {:ok, s3_config} <- S3Presigner.current_config(),
         {:ok, {outcome, upload}} <- persist_presign(scope, id, archive_name, byte_size) do
      upload_spec = build_upload_spec(upload, s3_config, opts)
      {:ok, {outcome, upload, upload_spec}}
    end
  end

  @doc """
  Marks a pending station archive upload in `scope` as completed, or returns an
  already-completed upload unchanged.
  """
  @spec complete(Scope.t(), Ecto.UUID.t()) :: complete_result()
  def complete(%Scope{} = scope, upload_id) do
    with {:ok, id} <- cast_uuid(upload_id) do
      persist_complete(scope, id)
    end
  end

  defp persist_complete(scope, id) do
    case Repo.transaction(fn ->
           Authorization.lock_editor!(scope)
           complete_in_transaction(scope, id)
         end) do
      {:ok, %StationArchiveUpload{} = upload} -> {:ok, upload}
      {:error, reason} when reason in [:forbidden, :not_found] -> {:error, reason}
      {:error, reason} -> raise "unexpected station archive complete error: #{inspect(reason)}"
    end
  end

  defp persist_presign(scope, id, archive_name, byte_size) do
    case Repo.transaction(fn ->
           Authorization.lock_editor!(scope)
           upsert_pending_upload(scope, id, archive_name, byte_size)
         end) do
      {:ok, {outcome, %StationArchiveUpload{} = upload}} ->
        {:ok, {outcome, upload}}

      {:error, reason} when reason in [:forbidden, :id_conflict] ->
        {:error, reason}

      {:error, %Ecto.Changeset{}} ->
        {:error, :validation_error}

      {:error, reason} ->
        raise "unexpected station archive presign error: #{inspect(reason)}"
    end
  end

  defp upsert_pending_upload(scope, id, archive_name, byte_size) do
    case locked_upload(id) do
      %StationArchiveUpload{} = existing ->
        if same_scope_and_size?(existing, scope, byte_size) do
          {:existing, existing}
        else
          Repo.rollback(:id_conflict)
        end

      nil ->
        insert_or_adopt_upload(scope, id, archive_name, byte_size)
    end
  end

  defp insert_or_adopt_upload(scope, id, archive_name, byte_size) do
    key = object_key(scope, id)

    changeset =
      StationArchiveUpload.create_changeset(scope, id, key, %{
        archive_name: archive_name,
        byte_size: byte_size
      })

    case Repo.insert(changeset, on_conflict: :nothing, conflict_target: :id) do
      {:ok, inserted} ->
        case locked_upload(id) do
          nil ->
            Repo.rollback(:upload_not_found)

          %StationArchiveUpload{} = persisted ->
            classify_persisted_upload(persisted, inserted, scope, byte_size)
        end

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp classify_persisted_upload(persisted, inserted, scope, byte_size) do
    cond do
      not same_scope_and_size?(persisted, scope, byte_size) ->
        Repo.rollback(:id_conflict)

      persisted.status == "pending" and
          DateTime.compare(persisted.inserted_at, inserted.inserted_at) == :eq ->
        {:created, persisted}

      true ->
        {:existing, persisted}
    end
  end

  defp complete_in_transaction(scope, id) do
    case locked_scoped_upload(scope, id) do
      nil ->
        Repo.rollback(:not_found)

      %StationArchiveUpload{status: "completed"} = upload ->
        upload

      %StationArchiveUpload{status: "pending"} = upload ->
        upload
        |> StationArchiveUpload.complete_changeset(DateTime.utc_now())
        |> Repo.update()
        |> case do
          {:ok, updated} -> updated
          {:error, changeset} -> Repo.rollback(changeset)
        end
    end
  end

  defp locked_upload(id) do
    Repo.one(from(upload in StationArchiveUpload, where: upload.id == ^id, lock: "FOR UPDATE"))
  end

  defp locked_scoped_upload(scope, id) do
    Repo.one(
      from(upload in StationArchiveUpload,
        where:
          upload.id == ^id and upload.organization_id == ^scope.organization_id and
            upload.gtfs_version_id == ^scope.gtfs_version_id and
            upload.stop_id == ^scope.station_id,
        lock: "FOR UPDATE"
      )
    )
  end

  defp same_scope_and_size?(%StationArchiveUpload{} = upload, %Scope{} = scope, byte_size) do
    upload.organization_id == scope.organization_id and
      upload.gtfs_version_id == scope.gtfs_version_id and
      upload.stop_id == scope.station_id and
      upload.byte_size == byte_size
  end

  defp object_key(%Scope{} = scope, id) do
    "org/#{scope.organization_id}/versions/#{scope.gtfs_version_id}/stations/#{scope.station_id}/archives/#{id}.zip"
  end

  defp build_upload_spec(%StationArchiveUpload{status: "completed"}, _s3_config, _opts), do: nil

  defp build_upload_spec(%StationArchiveUpload{status: "pending"} = upload, s3_config, opts) do
    signed_at =
      opts
      |> Keyword.get_lazy(:datetime, &DateTime.utc_now/0)
      |> DateTime.truncate(:second)

    content_length = Integer.to_string(upload.byte_size)

    url =
      S3Presigner.presign_url(s3_config, :put, upload.object_key,
        datetime: signed_at,
        expires_in: @presign_expires_in,
        headers: [
          {"Content-Type", @upload_content_type},
          {"Content-Length", content_length}
        ]
      )

    expires_at =
      signed_at
      |> DateTime.add(@presign_expires_in, :second)
      |> DateTime.to_iso8601()

    %{
      method: "PUT",
      url: url,
      headers: %{
        "Content-Type" => @upload_content_type,
        "Content-Length" => content_length
      },
      expires_at: expires_at
    }
  end

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_request}
    end
  end

  defp validate_archive_name(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and String.length(trimmed) <= @max_archive_name_length do
      {:ok, trimmed}
    else
      {:error, :validation_error}
    end
  end

  defp validate_archive_name(_value), do: {:error, :validation_error}

  defp validate_byte_size(value) when is_integer(value) and value > 0, do: {:ok, value}
  defp validate_byte_size(_value), do: {:error, :validation_error}

  defp validate_max_size(byte_size) when byte_size <= @max_upload_bytes, do: :ok
  defp validate_max_size(_byte_size), do: {:error, :payload_too_large}

  defp fetch_attr(attrs, key) when is_atom(key) do
    string_key = Atom.to_string(key)

    cond do
      Map.has_key?(attrs, key) -> Map.get(attrs, key)
      Map.has_key?(attrs, string_key) -> Map.get(attrs, string_key)
      true -> nil
    end
  end
end
