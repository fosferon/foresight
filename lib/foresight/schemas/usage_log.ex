defmodule Foresight.Schemas.UsageLog do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "usage_log" do
    field(:occurred_at, :utc_datetime_usec)
    field(:bank_id, :string)
    field(:tenant_id, :string)
    field(:operation, :string)
    field(:origin, :string)
    field(:job, :string)
    field(:mode, :string)
    field(:kind, :string)
    field(:role, :string)
    field(:provider, :string)
    field(:model, :string)
    field(:input_tokens, :integer, default: 0)
    field(:output_tokens, :integer, default: 0)
    field(:total_tokens, :integer, default: 0)
    field(:key_source, :string)
    field(:request_id, :string)
    field(:status, :string)
    field(:entry, :map)
  end
end
