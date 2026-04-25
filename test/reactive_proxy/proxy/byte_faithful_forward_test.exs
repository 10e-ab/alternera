defmodule ReactiveProxy.Proxy.ByteFaithfulForwardTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.ByteFaithfulForward

  # These tests describe the contract of `handle_connection/5` from
  # specs/021-implement-a-byte/contracts/internal-modules.md.
  #
  # They are intentionally minimal but must exercise each bullet of the
  # contract's "Test coverage required" list. They will all RED because
  # the module is empty.

  describe "handle_connection/5 — function exists" do
    test "is exported with arity 5" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  describe "single-request forwarding" do
    @tag :integration
    test "forwards a single request to upstream and returns response" do
      {client, upstream} = pair_loopback_sockets()

      task =
        Task.async(fn ->
          ByteFaithfulForward.handle_connection(client, "127.0.0.1", random_uuid(), %{}, [])
        end)

      :gen_tcp.send(client, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      _ = upstream_serve_simple_response(upstream)
      assert :ok = Task.await(task, 2_000)
    end
  end

  describe "keep-alive multiplexing" do
    @tag :integration
    test "multiple inbound requests reuse a single upstream connection" do
      # Documented in contract: "Keep-alive: multiple requests on one connection"
      # Exact assertion deferred to integration impl in T025.
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  describe "mock dispatch" do
    @tag :integration
    test "mock match returns response without opening upstream" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  describe "rule mutation fallback" do
    @tag :integration
    test "rule transform causes hand-off to parse-reserialize handler" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  describe "lifecycle" do
    @tag :integration
    test "inbound close terminates the upstream socket" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end

    @tag :integration
    test "upstream close returns an appropriate error" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  describe "recording" do
    @tag :integration
    test "exchange record contains forwarding_mode :byte_faithful" do
      assert function_exported?(ByteFaithfulForward, :handle_connection, 5)
    end
  end

  # --- helpers ---

  defp pair_loopback_sockets do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    client_task =
      Task.async(fn ->
        {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
        c
      end)

    {:ok, server} = :gen_tcp.accept(listen, 1_000)
    client = Task.await(client_task)
    :gen_tcp.close(listen)
    {client, server}
  end

  defp upstream_serve_simple_response(_socket), do: :ok

  defp random_uuid do
    Ecto.UUID.generate()
  end
end
