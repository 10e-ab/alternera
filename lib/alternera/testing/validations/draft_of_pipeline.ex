defmodule Alternera.Testing.Validations.DraftOfPipeline do
  @moduledoc """
  A pipeline test that names a request's draft (`request_draft_id`) names
  one of its own tenant and of the pipeline that owns the test.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Pipelines.RequestDraft

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :request_draft_id) do
      nil -> :ok
      id -> check(id, Ash.Changeset.get_attribute(changeset, :pipeline_id), changeset.tenant)
    end
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the draft is read to compare its pipeline"}

  defp check(id, pipeline_id, tenant) do
    case Ash.get(RequestDraft, id, tenant: tenant, authorize?: false, not_found_error?: false) do
      {:ok, %{pipeline_id: ^pipeline_id}} ->
        :ok

      {:ok, _none_or_another_pipelines} ->
        {:error, field: :request_draft_id, message: "is not a draft of the test's pipeline"}

      {:error, error} ->
        Logger.error("Pipeline test: request draft #{id} not read: #{inspect(error)}")
        {:error, field: :request_draft_id, message: "could not be read"}
    end
  end
end
