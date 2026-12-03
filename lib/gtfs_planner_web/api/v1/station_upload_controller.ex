defmodule GtfsPlannerWeb.Api.V1.StationUploadController do
  use GtfsPlannerWeb, :controller

  alias GtfsPlanner.Gtfs
  alias GtfsPlanner.Gtfs.StationArchiveUpload

  @doc "POST /api/v1/versions/:version_id/stations/:station_id/station-uploads/presign"
  def presign(conn, %{"version_id" => version_id, "station_id" => station_id} = params) do
    with {:ok, version_id} <- cast_uuid(version_id),
         {:ok, station_id} <- cast_uuid(station_id),
         {:ok, upload_id} <- cast_uuid(params["id"]),
         {:ok, scope} <- resolve_scope(conn, version_id, station_id),
         {:ok, {outcome, upload, upload_spec}} <-
           Gtfs.presign_station_archive_upload(scope, %{
             id: upload_id,
             archive_name: params["archive_name"],
             byte_size: params["byte_size"]
           }) do
      status = if outcome == :created, do: :created, else: :ok

      conn
      |> put_status(status)
      |> json(%{data: serialize_upload(upload, upload_spec)})
    else
      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  def presign(conn, _params), do: render_error(conn, :bad_request)

  @doc "POST /api/v1/versions/:version_id/stations/:station_id/station-uploads/:id/complete"
  def complete(conn, %{"version_id" => version_id, "station_id" => station_id, "id" => id}) do
    with {:ok, version_id} <- cast_uuid(version_id),
         {:ok, station_id} <- cast_uuid(station_id),
         {:ok, upload_id} <- cast_uuid(id),
         {:ok, scope} <- resolve_scope(conn, version_id, station_id),
         {:ok, upload} <- Gtfs.complete_station_archive_upload(scope, upload_id) do
      conn
      |> put_status(:ok)
      |> json(%{data: serialize_upload(upload, nil)})
    else
      {:error, reason} ->
        render_error(conn, reason)
    end
  end

  def complete(conn, _params), do: render_error(conn, :bad_request)

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :bad_request}
    end
  end

  defp resolve_scope(conn, version_id, station_id) do
    case Gtfs.resolve_station_journal_scope(
           conn.assigns.current_organization_id,
           version_id,
           station_id,
           conn.assigns.current_user_id
         ) do
      {:ok, scope} -> {:ok, scope}
      {:error, :invalid_id} -> {:error, :bad_request}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp serialize_upload(%StationArchiveUpload{} = upload, upload_spec) do
    %{
      id: upload.id,
      status: upload.status,
      archive_name: upload.archive_name,
      byte_size: upload.byte_size,
      station_stop_id: upload.station_stop_id,
      object_key: upload.object_key,
      completed_at: format_completed_at(upload.completed_at),
      upload: upload_spec
    }
  end

  defp format_completed_at(nil), do: nil
  defp format_completed_at(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp render_error(conn, :bad_request), do: error(conn, 400, "bad_request")
  defp render_error(conn, :forbidden), do: error(conn, 403, "forbidden")
  defp render_error(conn, :not_found), do: error(conn, 404, "not_found")
  defp render_error(conn, :id_conflict), do: error(conn, 409, "id_conflict")
  defp render_error(conn, :payload_too_large), do: error(conn, 413, "payload_too_large")
  defp render_error(conn, :validation_error), do: error(conn, 422, "validation_error")
  defp render_error(conn, :service_unavailable), do: error(conn, 503, "service_unavailable")

  defp error(conn, status, code) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code}})
  end
end
