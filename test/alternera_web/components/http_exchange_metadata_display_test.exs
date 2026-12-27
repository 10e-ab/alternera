defmodule AlterneraWeb.Components.HttpExchangeMetadataDisplayTest do
  @moduledoc """
  The exchange row's recorded facts (`Alternera.Proxy.ExchangeMetadata`)
  on screen: the expanded row's **Metadata** field, one line per fact that
  was set, and the search view's test badge, which names the kind (mock or
  spy) from the row's metadata without loading the test.

  And where the pipelines' time went (`pipeline_time`): the table badge
  shows the sum of matching, request and response less outbound and its
  tooltip names each; the expanded row's Applied Pipelines line lists them. A row
  recorded without it keeps the request-head time.
  """
  use Alternera.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import Alternera.TestHelpers, only: [create_tenant: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraWeb.Components.HttpExchangeComponents

  # A live (flat) exchange: no request body keys, a response body.
  defp exchange(extra) do
    Map.merge(
      %{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://shop.example/orders",
        status_code: 200,
        response_time_us: 1_000,
        response_text_body: "ok"
      },
      extra
    )
  end

  defp details(exchange) do
    html = render_component(&HttpExchangeComponents.http_exchange_details/1, exchange: exchange)
    LazyHTML.from_fragment(html)
  end

  defp metadata_field(doc, id), do: LazyHTML.query(doc, "#exchange-metadata-#{id}")

  describe "a call that ran a draft" do
    defp pill(draft) do
      render_component(&HttpExchangeComponents.draft_pill/1, draft: draft, exchange_id: "x")
    end

    test "says which, in the row and expanded, with the way to the request" do
      id = Ecto.UUID.generate()
      draft = %{"ran" => "draft", "request_id" => id, "reference" => "456789ab"}
      exchange = exchange(%{metadata: %{"draft" => draft}})
      field = exchange |> details() |> LazyHTML.query("#exchange-draft-#{exchange.id}")

      assert LazyHTML.text(field) =~ "Draft of 456789ab"
      assert field |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["/requests/#{id}"]
      assert pill(%{ran: "draft", reference: "456789ab"}) =~ "Draft of 456789ab"
      assert pill(%{ran: "saved"}) =~ "Last saved version"
    end

    test "a refused header says why" do
      refused = %{"refused" => "the token is not known"}
      exchange = exchange(%{metadata: %{"draft" => refused}})
      field = exchange |> details() |> LazyHTML.query("#exchange-draft-#{exchange.id}")

      assert LazyHTML.text(field) =~ "the token is not known"
      assert pill(%{refused: "the token is not known"}) =~ "Draft refused"
    end

    test "every other exchange shows nothing" do
      exchange = exchange(%{metadata: %{}})
      refute LazyHTML.text(details(exchange)) =~ "Draft"
      refute pill(nil) =~ "span"
    end
  end

  describe "the Metadata field" do
    test "is absent when the metadata is empty" do
      exchange = exchange(%{metadata: %{}})
      doc = details(exchange)

      assert Enum.empty?(metadata_field(doc, exchange.id))
      refute LazyHTML.text(doc) =~ "Metadata"
    end

    test "is absent when the row carries no metadata key" do
      exchange = exchange(%{})
      doc = details(exchange)

      assert Enum.empty?(metadata_field(doc, exchange.id))
      refute LazyHTML.text(doc) =~ "Metadata"
    end

    test "lists each set fact on its own line" do
      exchange =
        exchange(%{
          metadata: %{
            "secrets" => ["request_headers", "url"],
            "body" => ["spooled"],
            "test_kind" => "mock"
          }
        })

      lines =
        exchange
        |> details()
        |> metadata_field(exchange.id)
        |> LazyHTML.query("p")
        |> Enum.map(&LazyHTML.text/1)

      assert lines == [
               "Secrets written to: request headers, URL",
               "Body: spooled to disk",
               "Test: mock"
             ]
    end

    test "names the pipeline time's pieces first" do
      exchange =
        exchange(%{
          metadata: %{
            "pipeline_time" => %{"match" => 5, "request" => 3, "response" => 2_889},
            "test_kind" => "spy"
          }
        })

      lines =
        exchange
        |> details()
        |> metadata_field(exchange.id)
        |> LazyHTML.query("p")
        |> Enum.map(&LazyHTML.text/1)

      assert lines == [
               "Pipeline time: matching 5 µs, request 3 µs, response 2.9 ms",
               "Test: spy"
             ]
    end

    test "names the outbound part when the steps waited on calls" do
      exchange =
        exchange(%{
          metadata: %{
            "pipeline_time" => %{
              "match" => 504,
              "request" => 325_670,
              "response" => 207,
              "outbound" => 320_120
            }
          }
        })

      lines =
        exchange
        |> details()
        |> metadata_field(exchange.id)
        |> LazyHTML.query("p")
        |> Enum.map(&LazyHTML.text/1)

      assert lines == [
               "Pipeline time: matching 504 µs, request 326 ms, response 207 µs, " <>
                 "of which outbound 320 ms"
             ]
    end

    test "names the steps' reductions last when the row has them" do
      exchange =
        exchange(%{
          metadata: %{
            "pipeline_time" => %{
              "match" => 5,
              "request" => 3,
              "response" => 2_889,
              "outbound" => 0,
              "reductions" => 12_345
            }
          }
        })

      lines =
        exchange
        |> details()
        |> metadata_field(exchange.id)
        |> LazyHTML.query("p")
        |> Enum.map(&LazyHTML.text/1)

      assert lines == [
               "Pipeline time: matching 5 µs, request 3 µs, response 2.9 ms, 12.3k reductions"
             ]
    end

    test "names the request headers and the spool" do
      exchange = exchange(%{metadata: %{"secrets" => ["request_headers"], "body" => ["spooled"]}})
      field = exchange |> details() |> metadata_field(exchange.id)

      text = LazyHTML.text(field)
      assert text =~ "request headers"
      assert text =~ "spooled"
      refute text =~ "Test:"
    end
  end

  describe "the table's Pipelines badge" do
    defp pipelines_badge(exchange) do
      html =
        render_component(&HttpExchangeComponents.pipelines_applied_badge/1,
          pipelines_applied: true,
          pipeline_mode: :compiled,
          compiled_pipelines_version: 4,
          pipeline_time: exchange.pipeline_evaluation_time_us,
          pipeline_time_pieces: HttpExchangeComponents.pipeline_time_pieces(exchange),
          exchange_id: exchange.id
        )

      [badge] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#pipelines-badge-#{exchange.id}")
        |> Enum.to_list()

      badge
    end

    defp title(badge), do: badge |> LazyHTML.attribute("title") |> hd()

    test "shows the total and names match and execution in the tooltip" do
      badge =
        pipelines_badge(
          exchange(%{
            pipeline_evaluation_time_us: 8,
            metadata: %{"pipeline_time" => %{"match" => 5, "request" => 3, "response" => 2_889}}
          })
        )

      assert badge |> LazyHTML.text() |> String.trim() == "2.9 ms"

      assert title(badge) ==
               "Mode: Compiled · Version: v4 · " <>
                 "Pipelines 2.9 ms: match 5 µs, execution 2.9 ms (request 3 µs, response 2.9 ms)"
    end

    test "leaves outbound out of the total and names it in the tooltip" do
      badge =
        pipelines_badge(
          exchange(%{
            pipeline_evaluation_time_us: 8,
            metadata: %{
              "pipeline_time" => %{
                "match" => 5,
                "request" => 3_100,
                "response" => 2_889,
                "outbound" => 2_500
              }
            }
          })
        )

      assert badge |> LazyHTML.text() |> String.trim() == "3.5 ms"

      assert title(badge) ==
               "Mode: Compiled · Version: v4 · Pipelines 3.5 ms (6.0 ms less 2.5 ms " <>
                 "outbound): match 5 µs, execution 6.0 ms (request 3.1 ms, response 2.9 ms)"
    end

    test "without the pieces shows the request-head time, explained" do
      badge = pipelines_badge(exchange(%{pipeline_evaluation_time_us: 8, metadata: %{}}))

      assert badge |> LazyHTML.text() |> String.trim() == "8 µs"
      assert title(badge) =~ "Request-head pipeline time"
      refute title(badge) =~ "matching 5"
    end
  end

  describe "the Applied Pipelines line" do
    defp applied(extra) do
      tenant = create_tenant(%{})
      pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Timed"})

      exchange(
        Map.merge(
          %{
            tenant_id: tenant.id,
            pipelines_applied: true,
            applied_pipeline_ids: [pipeline.id],
            pipeline_evaluation_mode: :compiled,
            pipeline_evaluation_time_us: 8
          },
          extra
        )
      )
    end

    test "lists the three pieces when the row has them" do
      exchange =
        applied(%{
          metadata: %{"pipeline_time" => %{"match" => 5, "request" => 3, "response" => 2_889}}
        })

      doc = details(exchange)
      [span] = doc |> LazyHTML.query("#exchange-pipeline-time-#{exchange.id}") |> Enum.to_list()

      assert span |> LazyHTML.text() |> String.trim() ==
               "matching 5 µs · request 3 µs · response 2.9 ms"

      assert span |> LazyHTML.attribute("title") |> hd() =~ "Matching: host check"
      assert Enum.empty?(LazyHTML.query(doc, "#exchange-pipeline-head-time-#{exchange.id}"))
    end

    test "adds the outbound part, and none when it is zero" do
      time = %{"match" => 5, "request" => 3_100, "response" => 2_889}

      for {outbound, expected} <- [
            {2_500,
             "matching 5 µs · request 3.1 ms · response 2.9 ms · of which outbound 2.5 ms"},
            {0, "matching 5 µs · request 3.1 ms · response 2.9 ms"}
          ] do
        exchange = applied(%{metadata: %{"pipeline_time" => Map.put(time, "outbound", outbound)}})
        doc = details(exchange)
        [span] = doc |> LazyHTML.query("#exchange-pipeline-time-#{exchange.id}") |> Enum.to_list()

        assert span |> LazyHTML.text() |> String.trim() == expected
      end
    end

    test "keeps the request-head time for a row without them" do
      exchange = applied(%{metadata: %{}})
      doc = details(exchange)

      assert doc
             |> LazyHTML.query("#exchange-pipeline-head-time-#{exchange.id}")
             |> LazyHTML.text() =~ "8 µs request head (matching and head steps)"

      assert Enum.empty?(LazyHTML.query(doc, "#exchange-pipeline-time-#{exchange.id}"))
    end
  end

  describe "the search view's test badge" do
    defp badge(extra) do
      exchange_id = Ecto.UUID.generate()

      html =
        render_component(
          &HttpExchangeComponents.test_executed_badge/1,
          Keyword.merge(
            [
              test_executed: true,
              test_id: Ecto.UUID.generate(),
              exchange_id: exchange_id,
              show_details: false
            ],
            extra
          )
        )

      [badge] =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#test-badge-#{exchange_id}")
        |> Enum.to_list()

      badge
    end

    defp classes(badge), do: badge |> LazyHTML.attribute("class") |> hd()
    defp icon?(badge, icon), do: not Enum.empty?(LazyHTML.query(badge, "span.#{icon}"))

    test "says Mock for a mock" do
      assert badge(test_kind: :mock) |> LazyHTML.text() |> String.trim() == "Mock"
    end

    test "says Spy for a spy" do
      assert badge(test_kind: :spy) |> LazyHTML.text() |> String.trim() == "Spy"
    end

    test "says Test when the row does not name the kind, green when nothing failed" do
      badge = badge(test_kind: nil)

      assert badge |> LazyHTML.text() |> String.trim() == "Test"
      assert classes(badge) =~ "alternera-pill-green"
    end

    test "a spy with failed assertions gets the solid red failure pill" do
      badge = badge(test_kind: :spy, test_assertion_failed: true)

      assert classes(badge) =~ "bg-red-700"
      refute classes(badge) =~ "alternera-pill-orange"
      assert icon?(badge, "hero-x-circle")
    end

    test "a mock with failed assertions is orange with the beaker" do
      badge = badge(test_kind: :mock, test_assertion_failed: true)

      assert classes(badge) =~ "alternera-pill-orange"
      refute classes(badge) =~ "bg-red-700"
      assert icon?(badge, "hero-beaker")
    end

    test "failed assertions without a kind stay neutral orange" do
      badge = badge(test_assertion_failed: true)

      assert badge |> LazyHTML.text() |> String.trim() == "Test"
      assert classes(badge) =~ "alternera-pill-orange"
      assert icon?(badge, "hero-exclamation-circle")
    end
  end
end
