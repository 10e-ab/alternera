defmodule AlterneraProxy.FakeModelApi do
  @moduledoc """
  A fake model provider for the assistant's API backends (spec 059): a
  Bandit server answering `POST /v1/messages` (Anthropic) and
  `POST /chat/completions` (OpenAI-compatible) with Server-Sent Events from
  a script, and recording every request body.

  `start/1` takes the script, one answer per request in order:

    * `{:text, text}` — an answer that ends the turn;
    * `{:tool, name, input}` — an answer that calls the proxy's tool `name`
      (its MCP name, without the `mcp__alternera_proxy__` prefix);
    * `{:tool_without_id, name, input}` — the same, OpenAI-compatible only,
      with no id on the call, as some servers send it;
    * `{:tool_cut_off, name, partial_json}` — OpenAI-compatible only: a call
      whose arguments stop at `partial_json`, the answer ended by
      `finish_reason: "length"`;
    * `{:truncated, text}` — `{:text, text}` with the stream ending before
      its finish (no `message_stop`, no `finish_reason`), as a dropped
      connection leaves it;
    * `{:search, query, found}` — Anthropic only: a run of the API's own
      tool search, `server_tool_use` and `tool_search_tool_result` blocks
      naming the tools `found`, the answer stopped by `pause_turn`;
    * `{:http, status, body}` — an error answer;
    * `{:delay, ms, step}` — `step`, after `ms` milliseconds (a request
      still on its way).

  `GET /v1/models` and `GET /models` list two models, `model-new` and
  `model-old`; `listed_with/1` gives the key each listing came with.

  It returns `%{url: base_url, requests: agent}`; `requests/1` lists the
  decoded request bodies.
  """

  use Plug.Router

  plug :match
  plug Plug.Parsers, parsers: [:json], json_decoder: Jason
  plug :dispatch

  @doc "Starts the server with `script` (supervised by the calling test)."
  def start(script) do
    {:ok, agent} = Agent.start_link(fn -> %{script: script, requests: [], listings: []} end)

    {:ok, listener} =
      ExUnit.Callbacks.start_supervised(
        {Bandit, plug: {__MODULE__, agent}, port: 0, ip: :loopback, startup_log: false},
        id: {__MODULE__, make_ref()}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    %{url: "http://127.0.0.1:#{port}", requests: agent}
  end

  @doc "The request bodies received so far, oldest first."
  def requests(%{requests: agent}), do: Agent.get(agent, &Enum.reverse(&1.requests))

  @doc """
  The key each model listing came with, oldest first: the `x-api-key`
  header (Anthropic), else the `authorization` bearer (OpenAI-compatible),
  else nil.
  """
  def listed_with(%{requests: agent}), do: Agent.get(agent, &Enum.reverse(&1.listings))

  def init(agent), do: agent

  def call(conn, agent) do
    conn |> put_private(:fake_agent, agent) |> super([])
  end

  post "/v1/messages" do
    respond(conn, :anthropic)
  end

  post "/chat/completions" do
    respond(conn, :openai)
  end

  # The model lists both APIs answer (`Agent.Api.list_models/1`).
  get "/v1/models" do
    models(conn)
  end

  get "/models" do
    models(conn)
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp models(conn) do
    key =
      case {get_req_header(conn, "x-api-key"), get_req_header(conn, "authorization")} do
        {[key | _], _} -> key
        {[], ["Bearer " <> key | _]} -> key
        _ -> nil
      end

    Agent.update(conn.private.fake_agent, &%{&1 | listings: [key | &1.listings]})
    body = Jason.encode!(%{"data" => [%{"id" => "model-new"}, %{"id" => "model-old"}]})
    conn |> put_resp_content_type("application/json") |> send_resp(200, body)
  end

  defp respond(conn, provider) do
    agent = conn.private.fake_agent

    step =
      Agent.get_and_update(agent, fn state ->
        {step, rest} =
          case state.script do
            [step | rest] -> {step, rest}
            [] -> {{:text, "(no more scripted answers)"}, []}
          end

        {step, %{state | script: rest, requests: [conn.body_params | state.requests]}}
      end)

    step =
      case step do
        {:delay, ms, step} ->
          Process.sleep(ms)
          step

        step ->
          step
      end

    case step do
      {:http, status, body} ->
        conn |> put_resp_content_type("application/json") |> send_resp(status, body)

      step ->
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> send_chunked(200)

        Enum.reduce(events(provider, step), conn, fn event, conn ->
          {:ok, conn} = chunk(conn, event)
          conn
        end)
    end
  end

  defp events(:anthropic, {:truncated, text}) do
    events(:anthropic, {:text, text})
    |> Enum.reject(&(&1 =~ ~r/message_delta|message_stop/))
  end

  defp events(:openai, {:truncated, text}) do
    events(:openai, {:text, text}) |> Enum.reject(&(&1 =~ ~r/finish_reason|DONE/))
  end

  # ── Anthropic ───────────────────────────────────────────────────────────

  defp events(:anthropic, step) do
    blocks =
      case step do
        {:text, text} ->
          [
            sse("content_block_start", %{
              "type" => "content_block_start",
              "index" => 0,
              "content_block" => %{"type" => "thinking", "thinking" => "", "signature" => ""}
            }),
            sse("content_block_delta", %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{"type" => "signature_delta", "signature" => "sig-1"}
            }),
            sse("content_block_stop", %{"type" => "content_block_stop", "index" => 0}),
            sse("content_block_start", %{
              "type" => "content_block_start",
              "index" => 1,
              "content_block" => %{"type" => "text", "text" => ""}
            })
          ] ++
            Enum.map(split(text), fn piece ->
              sse("content_block_delta", %{
                "type" => "content_block_delta",
                "index" => 1,
                "delta" => %{"type" => "text_delta", "text" => piece}
              })
            end) ++
            [sse("content_block_stop", %{"type" => "content_block_stop", "index" => 1})]

        {:search, query, found} ->
          id = "srvtoolu_" <> Integer.to_string(System.unique_integer([:positive]))

          [
            sse("content_block_start", %{
              "type" => "content_block_start",
              "index" => 0,
              "content_block" => %{
                "type" => "server_tool_use",
                "id" => id,
                "name" => "tool_search_tool_bm25"
              }
            }),
            sse("content_block_delta", %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{
                "type" => "input_json_delta",
                "partial_json" => Jason.encode!(%{"query" => query})
              }
            }),
            sse("content_block_stop", %{"type" => "content_block_stop", "index" => 0}),
            sse("content_block_start", %{
              "type" => "content_block_start",
              "index" => 1,
              "content_block" => %{
                "type" => "tool_search_tool_result",
                "tool_use_id" => id,
                "content" => %{
                  "type" => "tool_search_tool_search_result",
                  "tool_references" =>
                    Enum.map(found, &%{"type" => "tool_reference", "tool_name" => &1})
                }
              }
            }),
            sse("content_block_stop", %{"type" => "content_block_stop", "index" => 1})
          ]

        {:tool, name, input} ->
          json = Jason.encode!(input)
          {first, second} = String.split_at(json, div(String.length(json), 2))

          [
            sse("content_block_start", %{
              "type" => "content_block_start",
              "index" => 0,
              "content_block" => %{
                "type" => "tool_use",
                "id" => "toolu_" <> Integer.to_string(System.unique_integer([:positive])),
                "name" => name,
                "input" => %{}
              }
            }),
            sse("content_block_delta", %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{"type" => "input_json_delta", "partial_json" => first}
            }),
            sse("content_block_delta", %{
              "type" => "content_block_delta",
              "index" => 0,
              "delta" => %{"type" => "input_json_delta", "partial_json" => second}
            }),
            sse("content_block_stop", %{"type" => "content_block_stop", "index" => 0})
          ]
      end

    stop =
      case step do
        {:tool, _, _} -> "tool_use"
        {:search, _, _} -> "pause_turn"
        _other -> "end_turn"
      end

    [
      sse("message_start", %{
        "type" => "message_start",
        "message" => %{"usage" => %{"input_tokens" => 10}}
      })
    ] ++
      blocks ++
      [
        sse("message_delta", %{
          "type" => "message_delta",
          "delta" => %{"stop_reason" => stop},
          "usage" => %{"output_tokens" => 5}
        }),
        sse("message_stop", %{"type" => "message_stop"})
      ]
  end

  # ── OpenAI-compatible ───────────────────────────────────────────────────

  defp events(:openai, {:text, text}) do
    Enum.map(split(text), &data(%{"choices" => [%{"delta" => %{"content" => &1}}]})) ++
      [
        data(%{"choices" => [%{"delta" => %{}, "finish_reason" => "stop"}]}),
        "data: [DONE]\n\n"
      ]
  end

  defp events(:openai, {:tool_cut_off, name, partial_json}) do
    [
      data(%{
        "choices" => [
          %{
            "delta" => %{
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => "call_cut",
                  "type" => "function",
                  "function" => %{"name" => name, "arguments" => partial_json}
                }
              ]
            }
          }
        ]
      }),
      data(%{"choices" => [%{"delta" => %{}, "finish_reason" => "length"}]}),
      "data: [DONE]\n\n"
    ]
  end

  defp events(:openai, {:tool_without_id, name, input}) do
    events(:openai, {:tool, name, input})
    |> Enum.map(&String.replace(&1, ~r/"id":"call_fake_[0-9]+",?/, ""))
  end

  defp events(:openai, {:tool, name, input}) do
    json = Jason.encode!(input)
    {first, second} = String.split_at(json, div(String.length(json), 2))
    id = "call_fake_" <> Integer.to_string(System.unique_integer([:positive]))

    [
      data(%{
        "choices" => [
          %{
            "delta" => %{
              "tool_calls" => [
                %{
                  "index" => 0,
                  "id" => id,
                  "type" => "function",
                  "function" => %{"name" => name, "arguments" => first}
                }
              ]
            }
          }
        ]
      }),
      data(%{
        "choices" => [
          %{
            "delta" => %{
              "tool_calls" => [%{"index" => 0, "function" => %{"arguments" => second}}]
            }
          }
        ]
      }),
      data(%{"choices" => [%{"delta" => %{}, "finish_reason" => "tool_calls"}]}),
      "data: [DONE]\n\n"
    ]
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"
  defp data(data), do: "data: #{Jason.encode!(data)}\n\n"

  # Text in a few pieces, so the turn's batching is exercised.
  defp split(text) do
    text
    |> String.split(" ")
    |> Enum.intersperse(" ")
    |> Enum.chunk_every(2)
    |> Enum.map(&Enum.join/1)
  end
end
