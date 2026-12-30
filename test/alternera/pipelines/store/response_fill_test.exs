defmodule Alternera.Pipelines.Store.ResponseFillTest do
  @moduledoc """
  `Store.ResponseFill` (spec 062 S4, research R8, R9): the copy of an
  upstream body a response cache keeps beside the client's stream. In
  memory up to the spill threshold, past it in a file under the tenant's
  `cache/` directory (mode 0600); dropped at once past the body limit or
  on any end that is not clean, its flight abandoned either way.
  """
  # async: false — one test lowers the instance's held-bytes budget.
  use Alternera.DataCase, async: false

  alias Alternera.BodyStorage
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Flight
  alias Alternera.Pipelines.Store.ResponseFill
  alias Alternera.Pipelines.Store.Writer
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.HeldBytesBudget

  @head %{status: 200, headers: [{"Content-Type", "text/plain"}, {"Connection", "close"}]}

  setup do
    %{tenant: Ecto.UUID.generate()}
  end

  defp fill(tenant, limits \\ %{}, opts \\ []) do
    key = Keyword.get(opts, :key, "k#{System.unique_integer([:positive])}")
    ref = {:private, "p", "1", "rc"}

    flight =
      if Keyword.get(opts, :flight, true) do
        flight_key = {tenant, ref, key}
        leader = {self(), make_ref()}
        assert :lead = Flight.join(flight_key, leader, 1_000)
        {flight_key, leader}
      end

    %{
      tenant: tenant,
      ref: ref,
      key: key,
      entry_key: key,
      flight: flight,
      ttl: nil,
      limits: limits,
      cache_id: "rc",
      reason: nil,
      active?: true
    }
  end

  defp cache_files(tenant) do
    tenant
    |> ResponseFill.cache_dir()
    |> Path.join("**/*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
  end

  # A waiter on the fill's flight, answering what it got.
  defp waiter(%{flight: {flight_key, _leader}}) do
    parent = self()

    spawn_link(fn ->
      send(parent, {:waited, Flight.join(flight_key, {self(), make_ref()}, 2_000)})
    end)

    # The waiter is parked once its join is in.
    Process.sleep(50)
  end

  test "a small body is kept in memory, the waiters get it", %{tenant: t} do
    f = fill(t)
    waiter(f)

    assert :ok =
             [f]
             |> ResponseFill.open(@head)
             |> ResponseFill.feed("hello ")
             |> ResponseFill.feed("world")
             |> ResponseFill.trailers([{"X-Sum", "1"}])
             |> ResponseFill.finalize()

    assert {:ok, %{value: value}} = Store.lookup(t, f.ref, f.key)
    assert value["body"] == "hello world"
    assert value["status"] == 200
    # The upstream connection's own headers are not kept.
    assert value["headers"] == [["Content-Type", "text/plain"]]
    assert value["trailers"] == [["X-Sum", "1"]]
    assert_receive {:waited, {:hit, %{value: %{"body" => "hello world"}}}}
    assert cache_files(t) == []
  end

  test "a body past the spill threshold is kept in a file of mode 0600", %{tenant: t} do
    f = fill(t, %{"spill_threshold_bytes" => 16})
    body = :binary.copy("x", 100)

    open = ResponseFill.open([f], @head)

    fed =
      Enum.reduce(1..10, open, fn _, acc -> ResponseFill.feed(acc, binary_part(body, 0, 10)) end)

    assert :ok = ResponseFill.finalize(fed)

    assert {:ok, %{value: %{"body" => {:file, path, 100}}}} = Store.lookup(t, f.ref, f.key)
    assert File.read!(path) == body
    assert String.starts_with?(path, ResponseFill.cache_dir(t))
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    # Only the store's name of the file is left: the copy's own is gone.
    assert cache_files(t) == [path]

    # A step or a tool sees the size, not the file.
    assert {:ok, %{"body" => nil, "body_bytes" => 100}, _meta} = Store.get(t, f.ref, f.key)

    # Deleting the entry releases its file.
    assert {:ok, true} = Store.delete(t, f.ref, f.key)
    refute File.exists?(path)
  end

  test "past the body limit the copy is dropped at once and the flight abandoned",
       %{tenant: t} do
    f = fill(t, %{"spill_threshold_bytes" => 8, "max_body_bytes" => 32})
    waiter(f)

    open = ResponseFill.open([f], @head)
    spilled = ResponseFill.feed(open, :binary.copy("a", 20))
    assert [_file] = cache_files(t)

    dropped = ResponseFill.feed(spilled, :binary.copy("b", 20))
    refute ResponseFill.keeping?(dropped)
    # Its file is gone, and the waiters were let go, before the body ends.
    assert cache_files(t) == []
    assert_receive {:waited, :go}

    assert {:bypass, "too_large"} =
             dropped |> ResponseFill.feed("more") |> ResponseFill.finalize()

    assert :miss = Store.lookup(t, f.ref, f.key)
  end

  test "a discarded copy leaves nothing and lets the waiters go", %{tenant: t} do
    f = fill(t, %{"spill_threshold_bytes" => 4})
    waiter(f)

    [f]
    |> ResponseFill.open(@head)
    |> ResponseFill.feed("0123456789")
    |> ResponseFill.discard("aborted")

    assert_receive {:waited, :go}
    assert cache_files(t) == []
    assert :miss = Store.lookup(t, f.ref, f.key)
  end

  test "a refused held-bytes claim sends the copy to a file from the first byte",
       %{tenant: t} do
    previous = HeldBytesBudget.set_limit(1)
    on_exit(fn -> HeldBytesBudget.set_limit(previous) end)

    f = fill(t)

    assert :ok =
             [f] |> ResponseFill.open(@head) |> ResponseFill.feed("ab") |> ResponseFill.finalize()

    assert {:ok, %{value: %{"body" => {:file, _path, 2}}}} = Store.lookup(t, f.ref, f.key)
  end

  test "a pinned hit keeps reading after the entry is evicted", %{tenant: t} do
    f = fill(t, %{"spill_threshold_bytes" => 4}, flight: false)

    assert :ok =
             [f]
             |> ResponseFill.open(@head)
             |> ResponseFill.feed("0123456789")
             |> ResponseFill.finalize()

    {:ok, entry} = Store.lookup(t, f.ref, f.key)
    assert {:ok, %{value: %{"body" => {:file, link, 10} = pinned}}} = ResponseFill.pin(entry, t)
    assert BodyStorage.held_file?(link)

    {:ok, true} = Store.delete(t, f.ref, f.key)
    assert Body.read(pinned) == "0123456789"
    Body.release(pinned)
    refute File.exists?(link)
  end

  test "store/2 keeps a held body, a file handle included", %{tenant: t} do
    f = fill(t, %{}, flight: false)
    assert :ok = ResponseFill.store(f, Map.merge(@head, %{body: {:inline, "held"}, trailers: []}))
    assert {:ok, %{value: %{"body" => "held"}}} = Store.lookup(t, f.ref, f.key)
  end

  # A header value cut from the head it came in keeps the whole head, which
  # the store's byte count does not see.
  test "a stored value keeps nothing but itself", %{tenant: tenant} do
    head = String.duplicate("h", 64 * 1024)
    slice = binary_part(head, 10, 100)
    ref = {:private, "p", "1", "rc"}

    for {key, value} <- [
          {"headers", %{"headers" => [["x-long", slice]], "trailers" => [[slice, "v"]]}},
          {"map", %{slice => {slice, [slice]}}}
        ] do
      entry = Writer.entry({tenant, ref, key}, key, :value, value)
      assert entry.value == value
      assert Enum.all?(binaries(entry.value), &(:binary.referenced_byte_size(&1) < 1_000))
    end
  end

  defp binaries(value) when is_binary(value), do: [value]
  defp binaries(value) when is_tuple(value), do: value |> Tuple.to_list() |> binaries()
  defp binaries(value) when is_map(value), do: value |> Map.to_list() |> binaries()
  defp binaries(value) when is_list(value), do: Enum.flat_map(value, &binaries/1)
end
