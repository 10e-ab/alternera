defmodule Alternera.EditingSessionHelpers do
  @moduledoc """
  Shared setup for the editing-session tests: a tenant with two admins and
  a log viewer, a pipeline, its session, and participants that are other
  processes forwarding what the session sends them.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SystemActor

  @doc "A rewrite step, a minimal valid one."
  def rewrite(id, value \\ "1") do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => value}}]}
    }
  end

  @doc """
  Tenant, admins `ada` and `bob`, log viewer `vic`, a pipeline with one
  step `tag`, and its session opened with `session_opts`.
  """
  def setup_session(session_opts \\ []) do
    tenant = create_tenant(%{name: "Editing #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "tenant_admin")
    vic = create_user(%{name: "Vic"})
    create_membership(vic, tenant, "log_viewer")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        before: [rewrite("tag")]
      })
      |> Ash.create!(actor: ada)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)
    {:ok, session} = Sessions.open(key, Keyword.merge([idle_ms: 60_000], session_opts))

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{
      tenant: tenant,
      ada: ada,
      bob: bob,
      vic: vic,
      pipeline: pipeline,
      key: key,
      session: session
    }
  end

  @doc "Joins from a process of its own that forwards every message as `{tag, message}`."
  def join_as(session, actor, tag, opts \\ []) do
    parent = self()

    pid =
      spawn_link(fn ->
        send(parent, {:joined, self(), Session.join(session, actor, opts)})
        forward(parent, tag)
      end)

    receive do
      {:joined, ^pid, {:ok, id, snap}} -> {pid, id, snap}
      {:joined, ^pid, error} -> {pid, error}
    after
      5_000 -> flunk("join did not answer")
    end
  end

  defp forward(parent, tag) do
    receive do
      :stop ->
        :ok

      message ->
        send(parent, {tag, message})
        forward(parent, tag)
    end
  end

  @doc """
  Drops from the test's mailbox everything `session` has sent so far to the
  participant forwarding as `tag` (`join_as/4`'s `forwarder`), and anything else
  waiting there. The session is synced first, so whatever its calls and
  messages up to now sent is in the forwarder's mailbox; a marker sent
  through the forwarder after it then arrives behind all of it.
  """
  def flush_participant(session, forwarder, tag) do
    _ = :sys.get_state(session)
    ref = make_ref()
    send(forwarder, {:flushed, ref})

    receive do
      {^tag, {:flushed, ^ref}} -> drain()
    after
      5_000 -> flunk("the participant forwarding as #{inspect(tag)} did not pass the marker on")
    end
  end

  defp drain do
    receive do
      _message -> drain()
    after
      0 -> :ok
    end
  end

  @doc """
  What `ask` gets from the session of `key`, or `none` when there is none.
  One that nobody is in any more stops after `:editing_idle_ms` (100 ms in
  tests), so it can end between the lookup and the call, which is `none` too;
  one that crashed still fails the test.
  """
  def ask_session(key, none, ask) do
    case Sessions.lookup(key) do
      nil -> none
      pid -> ask.(pid)
    end
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> none
  end

  @doc """
  Runs `fun` with the session's warnings let through and captured. The
  level is held with `Alternera.LogLevelHelpers` because async files raise
  it side by side.
  """
  def warnings(fun) do
    Alternera.LogLevelHelpers.raise_module_level(Session, :warning)
    ExUnit.CaptureLog.capture_log([level: :warning], fun)
  end

  @doc "The draft row."
  def draft(%{tenant: tenant, pipeline: pipeline}) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :pipeline, document_id: pipeline.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: tenant.id)
  end

  @doc "A `set_node` operation on the step `tag`."
  def set_tag(field, value),
    do: %{"type" => "set_node", "id" => "tag", "field" => field, "value" => value}
end
