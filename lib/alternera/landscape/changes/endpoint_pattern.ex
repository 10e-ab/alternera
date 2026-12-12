defmodule Alternera.Landscape.Changes.EndpointPattern do
  @moduledoc """
  Checks and normalises an endpoint's host pattern (`Landscape.SystemEndpoint`)
  and refuses a tie.

  The pattern is parsed by `Alternera.HostPattern` and stored as its
  canonical text. Only the exact and suffix tiers are taken: a pattern that
  matches every host (`*`, `*:443`) is refused, and so are globs and regular
  expressions, whose overlap with another pattern cannot be decided in
  general.

  The tie check runs in the action's transaction (`before_action`), once the
  system is known (an endpoint created with its system through
  `manage_relationship` has it only then). Two endpoints tie when their
  canonical texts are equal and their environment scopes overlap: no
  environment overlaps every environment. A tie with another system's
  endpoint is refused naming that system; one with the same system's, as a
  copy.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.HostPattern
  alias Alternera.Landscape.Matcher
  alias Alternera.Landscape.SystemEndpoint
  alias Alternera.SystemActor

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :host_pattern) or
         Ash.Changeset.changing_attribute?(changeset, :environment_id) do
      changeset
      |> normalise()
      |> Ash.Changeset.before_action(&refuse_tie/1)
    else
      changeset
    end
  end

  defp normalise(changeset) do
    pattern = Ash.Changeset.get_attribute(changeset, :host_pattern)

    case Matcher.parse_endpoint(pattern) do
      {:ok, parsed} ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :host_pattern,
          HostPattern.to_string(parsed)
        )

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :host_pattern, message: message)
    end
  end

  defp refuse_tie(changeset) do
    pattern = Ash.Changeset.get_attribute(changeset, :host_pattern)
    environment_id = Ash.Changeset.get_attribute(changeset, :environment_id)
    system_id = Ash.Changeset.get_attribute(changeset, :external_system_id)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant
    own_id = changeset.data && changeset.data.id

    query =
      SystemEndpoint
      |> Ash.Query.filter(host_pattern == ^pattern)
      |> Ash.Query.load([:external_system, :environment])

    query =
      if is_nil(environment_id),
        do: query,
        else: Ash.Query.filter(query, is_nil(environment_id) or environment_id == ^environment_id)

    query = if own_id, do: Ash.Query.filter(query, id != ^own_id), else: query

    case Ash.read(query, actor: SystemActor.new(), tenant: tenant_id, authorize?: false) do
      {:ok, []} ->
        changeset

      {:ok, [other | _]} ->
        Ash.Changeset.add_error(changeset,
          field: :host_pattern,
          message: tie_message(other, system_id)
        )

      {:error, error} ->
        Logger.error(
          "Could not check endpoint #{pattern} of tenant #{tenant_id} for ties: #{inspect(error)}"
        )

        Ash.Changeset.add_error(changeset,
          field: :host_pattern,
          message: "the tenant's endpoints could not be read to check for a tie"
        )
    end
  end

  defp tie_message(%{external_system_id: system_id} = other, system_id),
    do: "the system already has the endpoint #{other.host_pattern}#{scope(other)}"

  defp tie_message(other, _system_id) do
    system = other.external_system

    "#{other.host_pattern} already belongs to the system #{system.name} (#{system.key})" <>
      "#{scope(other)}; a host belongs to one system"
  end

  defp scope(%{environment: %{name: name}}), do: " in the environment #{name}"
  defp scope(_endpoint), do: " in every environment"
end
