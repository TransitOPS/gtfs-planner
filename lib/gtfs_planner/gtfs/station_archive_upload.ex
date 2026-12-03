defmodule GtfsPlanner.Gtfs.StationArchiveUpload do
  @moduledoc """
  Persisted record of a station project asset archive upload into private object storage.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias GtfsPlanner.Gtfs.StationJournal.Scope

  @statuses ~w(pending completed)
  @max_archive_name_length 200
  @primary_key {:id, :binary_id, autogenerate: false}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          organization_id: Ecto.UUID.t(),
          gtfs_version_id: Ecto.UUID.t() | nil,
          stop_id: Ecto.UUID.t() | nil,
          station_stop_id: String.t(),
          uploaded_by_user_id: Ecto.UUID.t() | nil,
          archive_name: String.t(),
          byte_size: pos_integer(),
          object_key: String.t(),
          status: String.t(),
          completed_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "station_archive_uploads" do
    belongs_to :organization, GtfsPlanner.Organizations.Organization
    belongs_to :gtfs_version, GtfsPlanner.Versions.GtfsVersion
    belongs_to :stop, GtfsPlanner.Gtfs.Stop
    belongs_to :uploaded_by_user, GtfsPlanner.Accounts.User

    field :station_stop_id, :string
    field :archive_name, :string
    field :byte_size, :integer
    field :object_key, :string
    field :status, :string
    field :completed_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Builds an insert changeset for a new pending upload from a trusted server
  `Scope`, server-generated `object_key`, validated UUID `id`, and validated
  client attributes (`archive_name`, `byte_size`).

  Scope, actor, object key, and status fields are set programmatically and never
  cast from client input.
  """
  @spec create_changeset(Scope.t(), Ecto.UUID.t(), String.t(), map()) :: Ecto.Changeset.t()
  def create_changeset(%Scope{} = scope, id, object_key, attrs)
      when is_binary(id) and is_binary(object_key) and is_map(attrs) do
    %__MODULE__{
      id: id,
      organization_id: scope.organization_id,
      gtfs_version_id: scope.gtfs_version_id,
      stop_id: scope.station_id,
      station_stop_id: scope.station_stop_id,
      uploaded_by_user_id: scope.actor_id,
      object_key: object_key,
      status: "pending"
    }
    |> cast(attrs, [:archive_name, :byte_size])
    |> validate_required([
      :id,
      :organization_id,
      :station_stop_id,
      :archive_name,
      :byte_size,
      :object_key,
      :status
    ])
    |> validate_length(:archive_name, min: 1, max: @max_archive_name_length)
    |> validate_number(:byte_size, greater_than: 0)
    |> validate_inclusion(:status, @statuses)
    |> check_constraint(:status, name: :station_archive_uploads_status_ck)
    |> check_constraint(:byte_size, name: :station_archive_uploads_byte_size_positive_ck)
    |> foreign_key_constraint(:organization_id)
    |> foreign_key_constraint(:gtfs_version_id)
    |> foreign_key_constraint(:stop_id)
    |> foreign_key_constraint(:uploaded_by_user_id)
  end

  @doc """
  Builds an update changeset marking a pending upload as completed.
  """
  @spec complete_changeset(t(), DateTime.t()) :: Ecto.Changeset.t()
  def complete_changeset(%__MODULE__{} = upload, %DateTime{} = completed_at) do
    upload
    |> change(status: "completed", completed_at: completed_at)
    |> validate_required([:status, :completed_at])
    |> validate_inclusion(:status, @statuses)
    |> check_constraint(:status, name: :station_archive_uploads_status_ck)
  end
end
