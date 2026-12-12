defmodule Alternera.Pipelines.Access do
  @moduledoc """
  A pipeline's access block: who may run it once it is picked
  (`access_groups`, `access_clients`, `access_scopes`).

  Pipelines are picked by host pattern, conditions and priority, so a check
  inside one pipeline is passed by a request that misses it and lands on
  another. The access block is checked after the pick instead, as
  `Runner.cascade_step/2` enters the pipeline: a client it does not allow is
  refused there, before any of the pipeline's steps runs, and the request
  does not fall through to a lower-priority pipeline.

  A block with all three lists empty allows anyone. Otherwise the client
  must have signed in, and:

  * when `access_groups` or `access_clients` is set, be a client
    named in `access_clients` or be in a group of `access_groups` (the
    groups `Proxy.ClientGroups` stamped into the request's `auth_info`; an
    unmapped token subject's come from its token, `Proxy.JwtSignIn`);
  * when `access_scopes` is set, carry every one of them (`auth_info.scopes`,
    from the token it signed in with; a client signed in another way
    carries none).

  A request has signed in when it names a client (either door) or a token
  subject mapped to no client. An anonymous client is never allowed by a
  block.

  The refusal is an error stop of type `forbidden` with status 403
  (`Runner.Error`), marked `refused` so no On error and no catch sees it:
  a handler that answered would undo the block. The proxy's error answer
  (`Pipelines.ErrorAnswer`) is sent, and the pipeline's execution records the
  error.

  A Call step's pipeline is not checked: the pipeline that calls it was.
  """

  alias Alternera.Pipelines.ErrorAnswer
  alias Alternera.Pipelines.Runner.Error

  @doc "Whether `pipeline` has an access block."
  @spec restricted?(map()) :: boolean()
  def restricted?(pipeline),
    do: groups(pipeline) != [] or clients(pipeline) != [] or scopes(pipeline) != []

  @doc "Whether the caller of `request` may run `pipeline`."
  @spec allows?(map(), map()) :: boolean()
  def allows?(pipeline, request) do
    auth_info = Map.get(request, :auth_info)

    not restricted?(pipeline) or
      (signed_in?(auth_info) and who_allowed?(pipeline, auth_info) and
         scopes_held?(pipeline, auth_info))
  end

  @doc "The error a refused client's request stops with, for `pipeline_id`."
  @spec forbidden(String.t() | nil) :: Error.t()
  def forbidden(pipeline_id) do
    Error.new("forbidden", ErrorAnswer.sentence("forbidden", 403),
      status: 403,
      pipeline_id: pipeline_id
    )
  end

  defp signed_in?(%{client_id: id}) when is_binary(id), do: true
  defp signed_in?(%{method: :jwt, subject: subject}) when is_binary(subject), do: true
  defp signed_in?(_auth_info), do: false

  defp who_allowed?(pipeline, auth_info) do
    case {groups(pipeline), clients(pipeline)} do
      {[], []} ->
        true

      {groups, clients} ->
        Map.get(auth_info, :client_id) in clients or
          Enum.any?(Map.get(auth_info, :groups) || [], &(&1 in groups))
    end
  end

  defp scopes_held?(pipeline, auth_info) do
    held = Map.get(auth_info, :scopes) || []
    Enum.all?(scopes(pipeline), &(&1 in held))
  end

  defp groups(pipeline), do: field(pipeline, :access_groups)
  defp clients(pipeline), do: field(pipeline, :access_clients)
  defp scopes(pipeline), do: field(pipeline, :access_scopes)

  defp field(pipeline, key) do
    case Map.get(pipeline, key, Map.get(pipeline, Atom.to_string(key))) do
      list when is_list(list) -> list
      _ -> []
    end
  end
end
