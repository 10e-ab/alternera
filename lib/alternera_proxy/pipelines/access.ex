defmodule AlterneraProxy.Pipelines.Access do
  @moduledoc """
  A pipeline's access block: who may run it once it is picked
  (`access_groups`, `access_proxy_users`, `access_scopes`).

  Pipelines are picked by host pattern, conditions and priority, so a check
  inside one pipeline is passed by a request that misses it and lands on
  another. The access block is checked after the pick instead, as
  `Runner.cascade_step/2` enters the pipeline: a caller it does not allow is
  refused there, before any of the pipeline's steps runs, and the request
  does not fall through to a lower-priority pipeline.

  A block with all three lists empty allows anyone. Otherwise the caller
  must have signed in, and:

  * when `access_groups` or `access_proxy_users` is set, be a proxy user
    named in `access_proxy_users` or be in a group of `access_groups` (the
    groups `Proxy.CallerGroups` stamped into the request's `auth_info`; an
    unmapped JWT caller's come from its token, `Proxy.JwtSignIn`);
  * when `access_scopes` is set, carry every one of them (`auth_info.scopes`,
    from the token it signed in with; a caller signed in another way
    carries none).

  A caller has signed in when it is a proxy user (either door) or a JWT
  caller with no proxy user. An anonymous caller is never allowed by a
  block.

  The refusal is an error stop of type `forbidden` with status 403
  (`Runner.Error`), marked `refused` so no On error and no catch sees it:
  a handler that answered would undo the block. The proxy's error answer
  (`Pipelines.ErrorAnswer`) is sent, and the pipeline's execution records the
  error.

  A stored block keeps applying when the `client_auth` licence lapses. The
  caller then has no groups (`CallerGroups.groups_for/1`), so a block by
  groups refuses everyone and a block by proxy users still allows them.
  A Call step's pipeline is not checked: the pipeline that calls it was.
  """

  alias AlterneraProxy.Pipelines.ErrorAnswer
  alias AlterneraProxy.Pipelines.Runner.Error

  @doc "Whether `pipeline` has an access block."
  @spec restricted?(map()) :: boolean()
  def restricted?(pipeline),
    do: groups(pipeline) != [] or proxy_users(pipeline) != [] or scopes(pipeline) != []

  @doc "Whether the caller of `request` may run `pipeline`."
  @spec allows?(map(), map()) :: boolean()
  def allows?(pipeline, request) do
    auth_info = Map.get(request, :auth_info)

    not restricted?(pipeline) or
      (signed_in?(auth_info) and who_allowed?(pipeline, auth_info) and
         scopes_held?(pipeline, auth_info))
  end

  @doc "The error a refused caller's request stops with, for `pipeline_id`."
  @spec forbidden(String.t() | nil) :: Error.t()
  def forbidden(pipeline_id) do
    Error.new("forbidden", ErrorAnswer.sentence("forbidden", 403),
      status: 403,
      pipeline_id: pipeline_id
    )
  end

  defp signed_in?(%{proxy_user_id: id}) when is_binary(id), do: true
  defp signed_in?(%{method: :jwt, subject: subject}) when is_binary(subject), do: true
  defp signed_in?(_auth_info), do: false

  defp who_allowed?(pipeline, auth_info) do
    case {groups(pipeline), proxy_users(pipeline)} do
      {[], []} ->
        true

      {groups, proxy_users} ->
        Map.get(auth_info, :proxy_user_id) in proxy_users or
          Enum.any?(Map.get(auth_info, :groups) || [], &(&1 in groups))
    end
  end

  defp scopes_held?(pipeline, auth_info) do
    held = Map.get(auth_info, :scopes) || []
    Enum.all?(scopes(pipeline), &(&1 in held))
  end

  defp groups(pipeline), do: field(pipeline, :access_groups)
  defp proxy_users(pipeline), do: field(pipeline, :access_proxy_users)
  defp scopes(pipeline), do: field(pipeline, :access_scopes)

  defp field(pipeline, key) do
    case Map.get(pipeline, key, Map.get(pipeline, Atom.to_string(key))) do
      list when is_list(list) -> list
      _ -> []
    end
  end
end
