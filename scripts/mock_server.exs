#!/usr/bin/env elixir

Mix.install([
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:jason, "~> 1.4"}
])

defmodule MockServer.Router do
  use Plug.Router

  plug :match
  plug :dispatch

  get "/fast" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Fast response",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/slow" do
    Process.sleep(500)
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{
      message: "Slow response",
      delay: "500ms",
      timestamp: DateTime.utc_now()
    }))
  end

  get "/json" do
    body = %{
      users: Enum.map(1..10, fn i ->
        %{
          id: i,
          name: "User #{i}",
          email: "user#{i}@example.com",
          created_at: DateTime.utc_now()
        }
      end),
      pagination: %{
        page: 1,
        per_page: 10,
        total: 10
      }
    }
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(body))
  end

  get "/large" do
    large_data = Enum.map(1..100, fn i ->
      %{
        id: i,
        data: String.duplicate("x", 100),
        timestamp: DateTime.utc_now()
      }
    end)
    
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(large_data))
  end

  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{
      error: "Not found",
      path: conn.request_path
    }))
  end
end

defmodule MockServer do
  @port 9999
  
  def start do
    IO.puts("🚀 Starting Bandit mock server on port #{@port}...")
    
    bandit_options = [
      port: @port,
      plug: MockServer.Router,
      thousand_island_options: [
        num_acceptors: 100
      ]
    ]
    
    case Bandit.start_link(bandit_options) do
      {:ok, pid} ->
        IO.puts("✅ Mock server running on http://localhost:#{@port}")
        {:ok, pid}
      {:error, reason} ->
        IO.puts("❌ Failed to start server: #{inspect(reason)}")
        {:error, reason}
    end
  end
  
  def keep_alive do
    Process.sleep(:infinity)
  end
end

# Start the server
case MockServer.start() do
  {:ok, _pid} ->
    MockServer.keep_alive()
  {:error, _reason} ->
    System.halt(1)
end