defmodule LLMProxy.Providers.StreamingSocketTest do
  # Streams from a real local HTTP server, not a Req test plug, so the response body
  # arrives over a socket and is read by the heartbeat worker, as in production.
  use ExUnit.Case, async: false

  alias LLMProxy.Providers.{Anthropic, OpenAI, Result}
  alias LLMProxy.Storage
  alias LLMProxy.Stream.{Event, Heartbeat}
  alias LLMProxy.TestSupport
  alias LLMProxy.TokenPool.Server, as: TokenPool

  defmodule Upstream do
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/v1/messages"} = conn, _opts) do
      stream(conn, [
        ~s({"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":3,"output_tokens":0}}}),
        ~s({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}),
        ~s({"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}),
        ~s({"type":"message_stop"})
      ])
    end

    def call(%{request_path: "/v1/chat/completions"} = conn, _opts) do
      stream(conn, [
        ~s({"id":"c1","choices":[{"index":0,"delta":{"role":"assistant","content":"Hi"}}]}),
        ~s({"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":1}}),
        "[DONE]"
      ])
    end

    def call(%{request_path: "/v1/endless/messages"} = conn, test: test) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> send_chunked(200)

      send(test, {:upstream_handler, self()})
      endless(conn)
    end

    def call(%{request_path: "/v1/failing/" <> _} = conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(429, ~s({"error":{"type":"rate_limit_error","message":"Slow down"}}))
    end

    # Cowboy stops the handler process when the client closes the connection.
    defp endless(conn) do
      data = ~s({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}})
      {:ok, conn} = chunk(conn, "data: #{data}\n\n")
      Process.sleep(10)
      endless(conn)
    end

    defp stream(conn, events) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> send_chunked(200)

      Enum.reduce(events, conn, fn data, conn ->
        {:ok, conn} = chunk(conn, "data: #{data}\n\n")
        conn
      end)
    end
  end

  setup do
    TestSupport.checkout_repo()
    :ok = TestSupport.allow_token_pool()
    TestSupport.clear_provider_tokens()
    TokenPool.clear_rate_limits()

    req_plug = Application.get_env(:llm_proxy, :req_plug)
    Application.delete_env(:llm_proxy, :req_plug)

    ref = make_ref()
    {:ok, _} = Plug.Cowboy.http(Upstream, [test: self()], port: 0, ref: ref, ip: {127, 0, 0, 1})

    on_exit(fn ->
      Plug.Cowboy.shutdown(ref)
      if req_plug, do: Application.put_env(:llm_proxy, :req_plug, req_plug)
    end)

    %{base_url: "http://127.0.0.1:#{:ranch.get_port(ref)}/v1"}
  end

  test "Anthropic streams can be read by the heartbeat worker", %{base_url: base_url} do
    {:ok, _token} = Storage.add_token("anthropic", "api-key", "key", %{proxy: base_url})

    body = %{
      "model" => "claude-test",
      "max_tokens" => 5,
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "hi"}]
    }

    assert {:ok, %Result{stream: stream}} = Anthropic.stream(body, "user-1")
    events = stream |> Heartbeat.wrap() |> Enum.to_list()

    refute Enum.any?(events, &match?(%Heartbeat.Failure{}, &1)), inspect(events)
    assert Enum.any?(events, &match?(%Event{data: %{"type" => "content_block_delta"}}, &1))
  end

  test "OpenAI-compatible streams can be read by the heartbeat worker", %{base_url: base_url} do
    {:ok, _token} = Storage.add_token("openai", "api-key", "key", %{proxy: base_url})

    body = %{"model" => "gpt-test", "messages" => [%{"role" => "user", "content" => "hi"}]}

    assert {:ok, %Result{stream: stream}} = OpenAI.stream(body, "user-1")
    events = stream |> Heartbeat.wrap() |> Enum.to_list()

    refute Enum.any?(events, &match?(%Heartbeat.Failure{}, &1)), inspect(events)
    assert [_ | _] = Enum.filter(events, &match?(%Event{}, &1))
  end

  test "an upstream error status keeps the provider's message", %{base_url: base_url} do
    {:ok, _token} =
      Storage.add_token("anthropic", "api-key", "key", %{proxy: base_url <> "/failing"})

    body = %{"model" => "claude-test", "max_tokens" => 5, "messages" => []}

    assert {:error, %Result{} = result} = Anthropic.stream(body, "user-1")
    assert result.status == 429
    assert inspect(result) =~ "Slow down"
  end

  test "stopping the reader early closes the upstream connection", %{base_url: base_url} do
    {:ok, _token} =
      Storage.add_token("anthropic", "api-key", "key", %{proxy: base_url <> "/endless"})

    body = %{"model" => "claude-test", "max_tokens" => 5, "stream" => true, "messages" => []}

    assert {:ok, %Result{stream: stream}} = Anthropic.stream(body, "user-1")
    assert_receive {:upstream_handler, handler}
    monitor = Process.monitor(handler)

    assert [%Event{}, %Event{}] = stream |> Heartbeat.wrap() |> Enum.take(2)

    assert_receive {:DOWN, ^monitor, :process, ^handler, _reason}, 2_000
  end
end
