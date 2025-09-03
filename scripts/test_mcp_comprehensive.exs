#!/usr/bin/env elixir

# Comprehensive MCP Tool Testing Script
# This script tests the ReactiveProxy MCP tool implementation

defmodule MCPTest do
  def run do
    base_url = "http://localhost:4000/mcp"

    tests = [
      %{
        name: "List available tools",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/list",
          "id" => 1
        }
      },
      %{
        name: "Get recent requests (limit 2)",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{"limit" => 2}
          },
          "id" => 2
        }
      },
      %{
        name: "Filter by POST method",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{
              "methods" => ["POST"],
              "limit" => 3
            }
          },
          "id" => 3
        }
      },
      %{
        name: "Filter by status 2xx",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{
              "status" => "2xx",
              "limit" => 3
            }
          },
          "id" => 4
        }
      },
      %{
        name: "Filter by URL containing 'services'",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{
              "url_contains" => "services",
              "limit" => 3
            }
          },
          "id" => 5
        }
      },
      %{
        name: "Filter by response time > 20ms",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{
              "response_time_min" => 20,
              "limit" => 3
            }
          },
          "id" => 6
        }
      },
      %{
        name: "Combined filters (POST + 2xx status)",
        request: %{
          "jsonrpc" => "2.0",
          "method" => "tools/call",
          "params" => %{
            "name" => "get_proxy_requests",
            "arguments" => %{
              "methods" => ["POST"],
              "status" => "2xx",
              "limit" => 2
            }
          },
          "id" => 7
        }
      }
    ]

    IO.puts("\n🚀 ReactiveProxy MCP Tool Test Suite")
    IO.puts("=" <> String.duplicate("=", 79))

    for test <- tests do
      IO.puts("\n📋 Test: #{test.name}")
      IO.puts("-" <> String.duplicate("-", 79))

      response = make_request(base_url, test.request)

      case response do
        {:ok, result} ->
          if Map.has_key?(result, "error") do
            IO.puts("❌ Error: #{inspect(result["error"])}")
          else
            IO.puts("✅ Success!")

            # Display summary based on test type
            if test.request["method"] == "tools/list" do
              tools = get_in(result, ["result", "tools"]) || []
              IO.puts("   Found #{length(tools)} tool(s)")

              for tool <- tools do
                IO.puts("   - #{tool["name"]}: #{String.slice(tool["description"], 0, 60)}...")
              end
            else
              # It's a tool call
              content = get_in(result, ["result", "content"]) || []

              if length(content) > 0 do
                text = Enum.at(content, 0)["text"]

                case Jason.decode(text) do
                  {:ok, data} ->
                    IO.puts("   Returned #{length(data)} request(s)")

                    for item <- Enum.take(data, 2) do
                      status = get_in(item, ["response", "status_code"]) || "N/A"
                      IO.puts("   - #{item["method"]} #{item["url"]} (Status: #{status})")
                    end

                  _ ->
                    IO.puts("   Response: #{String.slice(text, 0, 100)}...")
                end
              end
            end
          end

        {:error, reason} ->
          IO.puts("❌ Failed: #{reason}")
      end
    end

    IO.puts("\n" <> String.duplicate("=", 80))
    IO.puts("✨ Test suite completed!")
  end

  defp make_request(url, body) do
    headers = [{"Content-Type", "application/json"}]
    json_body = Jason.encode!(body)

    case :httpc.request(
           :post,
           {String.to_charlist(url), headers, 'application/json', json_body},
           [],
           []
         ) do
      {:ok, {{_, 200, _}, _, response_body}} ->
        case Jason.decode(response_body) do
          {:ok, parsed} -> {:ok, parsed}
          {:error, _} -> {:error, "Failed to parse response"}
        end

      {:ok, {{_, status, _}, _, _}} ->
        {:error, "HTTP #{status}"}

      {:error, reason} ->
        {:error, inspect(reason)}
    end
  end
end

# Ensure inets is started
:inets.start()

# Run the tests
MCPTest.run()
