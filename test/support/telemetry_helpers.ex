defmodule AlterneraProxy.TelemetryHelpers do
  @moduledoc """
  Shared helpers for telemetry emission tests.

  Wraps the `:telemetry_test.attach_event_handlers/2` +
  `assert_receive {event, ref, measurements, metadata}` + detach-on-exit
  pattern that every emission test in the tree repeats by hand (model:
  `test/alternera_proxy/proxy/stream_budget_test.exs`).

  ## Usage

      use AlterneraProxy.DataCase, async: false
      import AlterneraProxy.TelemetryHelpers

      test "emits the thing" do
        ref = attach([[:alternera_proxy, :hot_path, :total_request]])

        do_the_thing()

        assert {measurements, metadata} =
                 assert_event(ref, [:alternera_proxy, :hot_path, :total_request])

        assert metadata.protocol == :http1
      end

  `attach/1` registers an `on_exit` detach for every event handler it
  installs, so tests never leak handlers into the next test.

  ## Async tests

  A handler is global: it receives the event from every test running at the
  same time, not only its own. An async test passes `only:` — a metadata
  subset such as `%{tenant_id: tenant.id}` — to `assert_event/3`,
  `refute_event/3` and `collect_events/3`, which then skip any event whose
  metadata does not match. (`:metadata` is different: it asserts on the
  event it received.)
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  @default_timeout 1_000

  @doc """
  Attaches `self()` as the handler for `events` and returns the ref that
  `:telemetry_test` stamps into every delivered message.

  Accepts a single event name (list of atoms) or a list of event names.
  Handlers are detached automatically when the test exits.
  """
  def attach(event_or_events) do
    events = normalize_events(event_or_events)
    ref = :telemetry_test.attach_event_handlers(self(), events)

    on_exit(fn ->
      Enum.each(events, fn event -> :telemetry.detach({event, ref}) end)
    end)

    ref
  end

  @doc """
  Asserts that `event` was emitted under `ref` and returns
  `{measurements, metadata}`.

  ## Options

  - `:timeout` - milliseconds to wait (default #{@default_timeout})
  - `:metadata` - a map of key/value pairs that MUST be present in the
    emitted metadata (subset match, checked after receipt so the failure
    message shows the real payload)
  - `:only` - a metadata subset; events that do not match are skipped, as
    another test's would be (see "Async tests")
  """
  def assert_event(ref, event, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    expected_meta = Keyword.get(opts, :metadata, %{})

    case receive_matching(ref, event, Keyword.get(opts, :only, %{}), deadline(timeout)) do
      {measurements, metadata} ->
        assert_metadata_subset(event, expected_meta, metadata)
        {measurements, metadata}

      :timeout ->
        flunk("""
        Expected telemetry event #{inspect(event)} within #{timeout}ms, none received.
        Mailbox: #{inspect(drain_mailbox())}
        """)
    end
  end

  @doc """
  Asserts that `event` was NOT emitted under `ref` within `timeout`
  (default 100ms — this is a negative assertion, keep it cheap).
  """
  def refute_event(ref, event, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 100)

    case receive_matching(ref, event, Keyword.get(opts, :only, %{}), deadline(timeout)) do
      {measurements, metadata} ->
        flunk("""
        Expected NO telemetry event #{inspect(event)}, but received one.
        Measurements: #{inspect(measurements)}
        Metadata: #{inspect(metadata)}
        """)

      :timeout ->
        :ok
    end
  end

  @doc """
  Collects every `event` emission under `ref` that arrives within
  `timeout` (default 300ms) and returns them as a list of
  `{measurements, metadata}` tuples, in arrival order.

  Use for counting events (e.g. one `message` event per WS frame) rather
  than asserting a single emission.
  """
  def collect_events(ref, event, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 300)
    do_collect(ref, event, Keyword.get(opts, :only, %{}), deadline(timeout), [])
  end

  defp do_collect(ref, event, only, deadline, acc) do
    if System.monotonic_time(:millisecond) >= deadline do
      Enum.reverse(acc)
    else
      case receive_matching(ref, event, only, deadline) do
        {_measurements, _metadata} = hit -> do_collect(ref, event, only, deadline, [hit | acc])
        :timeout -> Enum.reverse(acc)
      end
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # The next `event` under `ref` whose metadata contains `only`, discarding
  # the ones that do not, or `:timeout` once `deadline` passes.
  defp receive_matching(ref, event, only, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^event, ^ref, measurements, metadata} ->
        if Enum.all?(only, fn {key, value} -> Map.get(metadata, key) == value end),
          do: {measurements, metadata},
          else: receive_matching(ref, event, only, deadline)
    after
      remaining -> :timeout
    end
  end

  defp normalize_events([first | _] = events) when is_list(first), do: events
  defp normalize_events([atom | _] = event) when is_atom(atom), do: [event]

  defp assert_metadata_subset(_event, expected, _actual) when map_size(expected) == 0, do: :ok

  defp assert_metadata_subset(event, expected, actual) do
    Enum.each(expected, fn {key, value} ->
      assert Map.has_key?(actual, key),
             "#{inspect(event)} metadata is missing #{inspect(key)}: #{inspect(actual)}"

      assert Map.fetch!(actual, key) == value,
             "#{inspect(event)} metadata #{inspect(key)} was #{inspect(Map.fetch!(actual, key))}, expected #{inspect(value)}"
    end)
  end

  defp drain_mailbox(acc \\ []) do
    receive do
      msg -> drain_mailbox([msg | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
