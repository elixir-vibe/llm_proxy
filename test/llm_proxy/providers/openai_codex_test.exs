defmodule LLMProxy.Providers.OpenAICodexTest do
  use ExUnit.Case

  alias LLMProxy.{Catalog, ModelDB}
  alias LLMProxy.Catalog.{Deployment, Model}
  alias LLMProxy.Providers.Attempt
  alias LLMProxy.Providers.{OpenAICodex, Registry, Result}
  alias LLMProxy.Providers.OpenAICodex.Events
  alias ReqLLM.StreamChunk

  test "identity and model discovery stays delegated" do
    assert OpenAICodex.name() == "openai-codex"
    assert OpenAICodex.native_protocol() == :openai
    assert OpenAICodex.models() == ModelDB.provider_model_ids(:openai_codex)

    assert {:ok, %{provider: :openai_codex, provider_model_id: "gpt-5.3-codex-spark"}} =
             ReqLLM.model("openai_codex:gpt-5.3-codex-spark")
  end

  test "Astra resolves with upstream model metadata" do
    assert {:ok, model} = ReqLLM.model("openai_codex:gpt-6-astra")
    assert model.provider == :openai_codex
    assert model.provider_model_id == "gpt-6-astra"
    assert model.capabilities.reasoning.enabled
  end

  test "Codex routes through existing catalog deployments" do
    Catalog.load([])

    Catalog.put_model(
      Model.new!(
        name: "codex",
        deployments: [
          Deployment.new!(provider: OpenAICodex, upstream_model: "gpt-5.3-codex-spark")
        ]
      )
    )

    assert {:ok, [%Attempt{provider: OpenAICodex, model: "gpt-5.3-codex-spark"}]} =
             Registry.resolve_attempts("codex")

    on_exit(fn -> Catalog.load([]) end)
  end

  test "ReqLLM options use OAuth token and WebSocket streaming" do
    token = %{token: account_token("acct_123")}

    opts = OpenAICodex.req_llm_opts(token, true)
    provider_options = Keyword.fetch!(opts, :provider_options)

    assert provider_options[:auth_mode] == :oauth
    assert provider_options[:access_token] == token.token
    assert provider_options[:chatgpt_account_id] == "acct_123"
    assert provider_options[:codex_originator] == "pi"
    assert provider_options[:openai_stream_transport] == :websocket
    assert opts[:connect_timeout] == LLMProxy.Config.provider_connect_timeout_ms()
    assert opts[:receive_timeout] == :infinity
  end

  test "proxied Codex streams use SSE through the proxy, since the WebSocket client cannot" do
    Application.put_env(:llm_proxy, :outbound_proxy, "http://squid:3128")
    on_exit(fn -> Application.delete_env(:llm_proxy, :outbound_proxy) end)

    opts = OpenAICodex.req_llm_opts(%{token: account_token("acct_123")}, true)

    assert opts[:provider_options][:openai_stream_transport] == :sse
    refute Keyword.has_key?(opts, :connect_timeout)

    assert opts[:req_http_options][:finch][:conn_opts][:proxy] == {:http, "squid", 3128, []}
  end

  test "forwards stable cache identity scoped to the API key for both protocols" do
    token = %{token: account_token("acct_cache")}

    for {parser, body} <- [
          {&OpenAICodex.request_from_chat_body/1,
           %{"messages" => [%{"role" => "user", "content" => "hello"}]}},
          {&OpenAICodex.request_from_responses_body/1,
           %{"input" => [%{"role" => "user", "content" => "hello"}]}}
        ] do
      {:ok, request} =
        parser.(
          Map.merge(body, %{"model" => "gpt-6-astra", "prompt_cache_key" => "client-session"})
        )

      first = OpenAICodex.generation_opts(request, token, "key-1", true)[:provider_options]
      repeated = OpenAICodex.generation_opts(request, token, "key-1", false)[:provider_options]
      other = OpenAICodex.generation_opts(request, token, "key-2", true)[:provider_options]
      assert first[:prompt_cache_key] == repeated[:prompt_cache_key]
      assert first[:session_id] == first[:prompt_cache_key]
      assert first[:prompt_cache_key] != other[:prompt_cache_key]
      assert byte_size(first[:prompt_cache_key]) == 64
      {:ok, model} = ReqLLM.model("openai_codex:gpt-6-astra")

      {:ok, wire} =
        ReqLLM.Providers.OpenAICodex.attach_websocket_stream(
          model,
          %ReqLLM.Context{messages: request.messages},
          OpenAICodex.generation_opts(request, token, "key-1", true)
        )

      assert wire.canonical_json["prompt_cache_key"] == first[:prompt_cache_key]
      assert {"session-id", first[:session_id]} in wire.headers
    end
  end

  test "metadata session identity works without a cache override" do
    {:ok, request} =
      OpenAICodex.request_from_chat_body(%{
        "model" => "gpt-6-astra",
        "messages" => [%{"role" => "user", "content" => "hello"}],
        "metadata" => %{"session_id" => "session", "thread_id" => "thread"}
      })

    opts =
      OpenAICodex.generation_opts(request, %{token: account_token("acct_cache")}, "key-1", true)[
        :provider_options
      ]

    assert opts[:session_id] == opts[:prompt_cache_key]
    assert is_binary(opts[:thread_id])
    refute opts[:thread_id] == opts[:session_id]
  end

  test "buffered Codex options prepare an upstream request" do
    opts =
      OpenAICodex.req_llm_opts(%{token: account_token("acct_123")}, false)
      |> Keyword.put(:reasoning_effort, :low)

    assert {:ok, %Req.Request{} = request} =
             ReqLLM.Providers.OpenAICodex.prepare_request(
               :chat,
               "openai_codex:gpt-6-astra",
               "Reply with OK.",
               opts
             )

    assert request.options[:finch][:conn_opts][:transport_opts][:timeout] ==
             LLMProxy.Config.provider_connect_timeout_ms()

    assert request.options[:finch][:pool_timeout] ==
             LLMProxy.Config.provider_connect_timeout_ms()

    assert request.options[:receive_timeout] == :infinity
    refute Keyword.has_key?(request.options[:finch], :name)
    refute Map.has_key?(request.options, :connect_options)
  end

  test "buffered Codex generation reaches the HTTP transport" do
    Req.Test.stub(__MODULE__, fn conn ->
      send(self(), :codex_http_called)
      Req.Test.json(conn, %{"error" => %{"message" => "test upstream failure"}})
    end)

    opts =
      OpenAICodex.req_llm_opts(%{token: account_token("acct_123")}, false)
      |> Keyword.put(:reasoning_effort, :low)
      |> Keyword.update!(:req_http_options, &Keyword.put(&1, :plug, {Req.Test, __MODULE__}))

    ReqLLM.generate_text("openai_codex:gpt-6-astra", "Reply with OK.", opts)
    assert_received :codex_http_called
  end

  test "Chat input preserves tools for ReqLLM generation" do
    tool = %{
      "type" => "function",
      "function" => %{
        "name" => "add",
        "parameters" => %{
          "type" => "object",
          "properties" => %{"a" => %{"type" => "number"}},
          "required" => ["a"]
        }
      }
    }

    assert {:ok, request} =
             OpenAICodex.request_from_chat_body(%{
               "model" => "gpt-5.3-codex-spark",
               "messages" => [%{"role" => "user", "content" => "use add"}],
               "tools" => [tool],
               "tool_choice" => "auto"
             })

    assert request.model == "gpt-5.3-codex-spark"
    assert request.tools == [tool]
    assert request.tool_choice == "auto"
    assert [%{role: :user}] = request.messages
  end

  test "Responses named tool choice uses ReqLLM canonical form" do
    assert {:ok, request} =
             OpenAICodex.request_from_responses_body(%{
               "model" => "gpt-5.6-sol",
               "input" => [%{"role" => "user", "content" => "use lookup"}],
               "tool_choice" => %{"type" => "function", "name" => "lookup"}
             })

    assert request.tool_choice == %{type: "tool", name: "lookup"}
  end

  test "Responses input is converted into ReqLLM context messages" do
    {:ok, context} =
      OpenAICodex.context_from_responses_body(%{
        "input" => [
          %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "hello"}]},
          %{"type" => "function_call_output", "call_id" => "call_1", "output" => "42"}
        ]
      })

    assert length(context.messages) == 2
    assert Enum.at(context.messages, 0).role == :user
    assert Enum.at(context.messages, 0).content |> hd() |> Map.fetch!(:text) == "hello"
    assert Enum.at(context.messages, 1).role == :tool
    assert Enum.at(context.messages, 1).tool_call_id == "call_1"
  end

  test "lazy stream errors preserve a safe upstream reason" do
    result =
      OpenAICodex.stream_error(
        RuntimeError.exception("WebSocket closed 1000"),
        nil,
        "gpt-5.6-codex"
      )

    assert result.status == 502
    assert result.error == "WebSocket closed 1000"

    assert Result.client_error(result) == %{
             "message" => "WebSocket closed 1000",
             "type" => "upstream_error",
             "code" => "upstream_error",
             "status" => 502
           }
  end

  test "extract_usage handles Responses usage" do
    usage = OpenAICodex.extract_usage(%{"usage" => %{"input_tokens" => 4, "output_tokens" => 5}})

    assert usage.input_tokens == 4
    assert usage.output_tokens == 5
  end

  test "stream chunks are converted to Responses events" do
    text_event = Events.responses_event(StreamChunk.text("hi"))
    assert text_event.data["type"] == "response.output_text.delta"
    assert text_event.data["delta"] == "hi"

    terminal_event =
      Events.responses_event(
        StreamChunk.meta(%{
          terminal?: true,
          finish_reason: :stop,
          usage: %{input_tokens: 2, output_tokens: 3}
        })
      )

    assert terminal_event.data["type"] == "response.completed"
    assert terminal_event.usage.input_tokens == 2
    assert terminal_event.usage.output_tokens == 3
  end

  test "stream chunks are converted to OpenAI chat events" do
    event = Events.openai_chat_event(StreamChunk.text("hello"), "gpt-5.3-codex-spark")

    assert [%{"delta" => %{"content" => "hello"}}] = event.data["choices"]
    assert event.data["model"] == "gpt-5.3-codex-spark"
  end

  test "OpenAI chat stream conversion normalizes tool indexes and terminal finish" do
    chunks = [
      StreamChunk.tool_call("add", %{}, %{id: "call_1", index: 1}),
      StreamChunk.meta(%{tool_call_args: %{index: 1, fragment: ~s({"a":2,"b":3})}}),
      StreamChunk.meta(%{terminal?: true, finish_reason: :stop, usage: %{input_tokens: 1}})
    ]

    [tool_start, args, terminal] =
      chunks
      |> Events.openai_chat_events("gpt-5.3-codex-spark")
      |> Enum.to_list()

    assert [%{"delta" => %{"tool_calls" => [start]}}] = tool_start.data["choices"]
    assert start["index"] == 0
    assert start["id"] == "call_1"
    assert start["function"]["name"] == "add"
    assert start["function"]["arguments"] == ""

    assert [%{"delta" => %{"tool_calls" => [arg_delta]}}] = args.data["choices"]
    assert arg_delta["index"] == 0
    assert arg_delta["function"]["arguments"] == ~s({"a":2,"b":3})

    assert [%{"finish_reason" => "tool_calls"}] = terminal.data["choices"]
  end

  defp account_token(account_id) do
    header = Base.url_encode64(Jason.encode!(%{"alg" => "none"}), padding: false)

    payload =
      %{"https://api.openai.com/auth" => %{"chatgpt_account_id" => account_id}}
      |> Jason.encode!()
      |> Base.url_encode64(padding: false)

    header <> "." <> payload <> ".signature"
  end
end
