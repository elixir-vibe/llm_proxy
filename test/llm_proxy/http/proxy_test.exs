defmodule LLMProxy.HTTP.ProxyTest do
  use ExUnit.Case, async: false

  alias LLMProxy.HTTP.Proxy
  alias LLMProxy.Providers.{Anthropic, Attempt, ReqLLM, Result}
  alias LLMProxy.Storage
  alias LLMProxy.Stream.{Event, Heartbeat}
  alias LLMProxy.TestSupport
  alias LLMProxy.TokenPool.Server, as: TokenPool

  @env ~w(HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy)

  # A forward proxy that answers in place of the provider and reports which host each
  # request was for. Tokens point at `upstream.invalid`, which does not resolve, so a
  # request can only succeed through the proxy.
  defmodule ForwardProxy do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, test: test) do
      {:ok, body, conn} = read_body(conn)
      send(test, {:proxied, conn.host, conn.request_path})
      respond(conn, conn.request_path, Jason.decode!(body))
    end

    defp respond(conn, "/v1/messages", %{"stream" => true}) do
      sse(conn, [
        ~s({"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":3,"output_tokens":0}}}),
        ~s({"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}),
        ~s({"type":"message_stop"})
      ])
    end

    defp respond(conn, "/v1/messages", _body) do
      json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => "Hi"}],
        "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
      })
    end

    defp respond(conn, "/v1/chat/completions", %{"stream" => true}) do
      sse(conn, [
        ~s({"id":"c1","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{"role":"assistant","content":"Hi"}}]}),
        ~s({"id":"c1","object":"chat.completion.chunk","model":"m","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}),
        "[DONE]"
      ])
    end

    defp respond(conn, "/v1/chat/completions", _body) do
      json(conn, %{
        "id" => "c1",
        "object" => "chat.completion",
        "model" => "m",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "Hi"},
            "finish_reason" => "stop"
          }
        ],
        "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 1, "total_tokens" => 4}
      })
    end

    defp json(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end

    defp sse(conn, events) do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

      Enum.reduce(events, conn, fn data, conn ->
        {:ok, conn} = chunk(conn, "data: #{data}\n\n")
        conn
      end)
    end
  end

  setup do
    saved_env = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    saved_config =
      Map.new(
        [:outbound_proxy, :outbound_no_proxy, :req_plug, :providers],
        &{&1, Application.fetch_env(:llm_proxy, &1)}
      )

    Application.delete_env(:llm_proxy, :outbound_proxy)
    Application.delete_env(:llm_proxy, :outbound_no_proxy)

    on_exit(fn ->
      Enum.each(saved_env, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      Enum.each(saved_config, fn
        {key, :error} -> Application.delete_env(:llm_proxy, key)
        {key, {:ok, value}} -> Application.put_env(:llm_proxy, key, value)
      end)
    end)
  end

  describe "conn_opts/1" do
    test "connects directly without a setting or environment variable" do
      assert Proxy.conn_opts("https://api.anthropic.com/v1") == []
    end

    test "uses the configured proxy for every scheme" do
      Application.put_env(:llm_proxy, :outbound_proxy, "http://squid:3128")

      assert Proxy.conn_opts("https://api.anthropic.com/v1") == [
               proxy: {:http, "squid", 3128, []}
             ]

      assert Proxy.conn_opts("http://localhost:8080") == [proxy: {:http, "squid", 3128, []}]
    end

    test "picks the environment variable for the request's scheme, in either case" do
      System.put_env("https_proxy", "http://secure-proxy:3128")
      System.put_env("HTTP_PROXY", "plain-proxy:8080")

      assert Proxy.conn_opts("https://api.openai.com") == [
               proxy: {:http, "secure-proxy", 3128, []}
             ]

      assert Proxy.conn_opts("http://internal.example") == [
               proxy: {:http, "plain-proxy", 8080, []}
             ]
    end

    test "outbound_proxy: false ignores the environment" do
      System.put_env("HTTPS_PROXY", "http://squid:3128")
      Application.put_env(:llm_proxy, :outbound_proxy, false)

      assert Proxy.conn_opts("https://api.anthropic.com") == []
    end

    test "sends credentials in the proxy URL as Proxy-Authorization" do
      Application.put_env(:llm_proxy, :outbound_proxy, "http://user:p%40ss@squid:3128")

      assert [proxy: {:http, "squid", 3128, []}, proxy_headers: [{"proxy-authorization", auth}]] =
               Proxy.conn_opts("https://api.anthropic.com")

      assert auth == "Basic " <> Base.encode64("user:p@ss")
    end

    test "NO_PROXY matches exact hosts, domains with their subdomains, and *" do
      System.put_env("HTTPS_PROXY", "http://squid:3128")
      System.put_env("NO_PROXY", "localhost, .internal.example, corp.example:443, [::1]")

      for url <- ~w(https://localhost https://a.internal.example https://internal.example
                    https://api.corp.example https://[::1]:4000) do
        assert Proxy.conn_opts(url) == [], url
      end

      assert Proxy.conn_opts("https://notcorp.example") != []
      assert Proxy.conn_opts("https://api.anthropic.com") != []

      System.put_env("NO_PROXY", "*")
      assert Proxy.conn_opts("https://api.anthropic.com") == []
    end

    test "outbound_no_proxy takes precedence over NO_PROXY" do
      Application.put_env(:llm_proxy, :outbound_proxy, "http://squid:3128")
      Application.put_env(:llm_proxy, :outbound_no_proxy, ["api.openai.com"])
      System.put_env("NO_PROXY", "api.anthropic.com")

      assert Proxy.conn_opts("https://api.openai.com") == []
      assert Proxy.conn_opts("https://api.anthropic.com") != []
    end

    test "rejects a proxy that is not an HTTP URL, without echoing credentials" do
      Application.put_env(:llm_proxy, :outbound_proxy, "socks5://user:secret@proxy:1080")

      error = assert_raise ArgumentError, fn -> Proxy.conn_opts("https://api.openai.com") end
      refute error.message =~ "secret"
    end
  end

  describe "put_req_options/2" do
    setup do
      Application.put_env(:llm_proxy, :outbound_proxy, "http://squid:3128")
    end

    test "merges into existing Finch connection options" do
      opts = [finch: [conn_opts: [transport_opts: [timeout: 5]], pool_timeout: 5]]

      assert Proxy.put_req_options(opts, "https://api.openai.com") == [
               finch: [
                 conn_opts: [transport_opts: [timeout: 5], proxy: {:http, "squid", 3128, []}],
                 pool_timeout: 5
               ]
             ]
    end

    test "uses connect_options when they are already set, since Req accepts only one" do
      assert Proxy.put_req_options([connect_options: [timeout: 5]], "https://api.openai.com") ==
               [connect_options: [timeout: 5, proxy: {:http, "squid", 3128, []}]]
    end

    test "leaves a named Finch pool alone" do
      assert Proxy.put_req_options([finch: [name: MyFinch]], "https://api.openai.com") ==
               [finch: [name: MyFinch]]
    end
  end

  describe "provider traffic" do
    setup do
      TestSupport.checkout_repo()
      :ok = TestSupport.allow_token_pool()
      TestSupport.clear_provider_tokens()
      TokenPool.clear_rate_limits()
      Application.delete_env(:llm_proxy, :req_plug)

      ref = make_ref()

      {:ok, _} =
        Plug.Cowboy.http(ForwardProxy, [test: self()], port: 0, ref: ref, ip: {127, 0, 0, 1})

      on_exit(fn -> Plug.Cowboy.shutdown(ref) end)

      server = "http://127.0.0.1:#{:ranch.get_port(ref)}"
      Application.put_env(:llm_proxy, :outbound_proxy, server)
      %{server: server}
    end

    test "built-in provider calls and streams go through the proxy" do
      {:ok, _} =
        Storage.add_token("anthropic", "api-key", "key", %{proxy: "http://upstream.invalid/v1"})

      body = %{"model" => "claude-test", "max_tokens" => 5, "messages" => []}

      assert {:ok, %Result{response: %{"id" => "msg_1"}}} = Anthropic.call(body, "user-1")
      assert_received {:proxied, "upstream.invalid", "/v1/messages"}

      assert {:ok, %Result{stream: stream}} =
               Anthropic.stream(Map.put(body, "stream", true), "user-1")

      events = stream |> Heartbeat.wrap() |> Enum.to_list()
      assert Enum.any?(events, &match?(%Event{data: %{"type" => "content_block_delta"}}, &1))
      assert_received {:proxied, "upstream.invalid", "/v1/messages"}
    end

    test "ReqLLM provider calls and streams go through the proxy" do
      Application.put_env(:llm_proxy, :providers, %{
        "proxied-test" => %{adapter: "openai", base_url: "http://upstream.invalid/v1"}
      })

      {:ok, _} = Storage.add_token("proxied-pool", "api-key", "key")

      attempt = %Attempt{
        provider: ReqLLM,
        provider_name: "proxied-test",
        model: "proxied-model",
        token_pool: "proxied-pool"
      }

      body = %{"model" => "proxied-model", "messages" => [%{"role" => "user", "content" => "hi"}]}

      assert {:ok, %Result{}} = ReqLLM.call(body, "user-1", attempt)
      assert_received {:proxied, "upstream.invalid", "/v1/chat/completions"}

      assert {:ok, %Result{stream: stream}} = ReqLLM.stream(body, "user-1", attempt)
      assert [_ | _] = Enum.to_list(stream)
      assert_received {:proxied, "upstream.invalid", "/v1/chat/completions"}
    end

    test "hosts in NO_PROXY connect directly", %{server: server} do
      # The configured proxy refuses connections, so only a direct request succeeds.
      Application.put_env(:llm_proxy, :outbound_proxy, "http://127.0.0.1:1")
      System.put_env("NO_PROXY", "127.0.0.1")

      {:ok, _} = Storage.add_token("anthropic", "api-key", "key", %{proxy: server <> "/v1"})

      body = %{"model" => "claude-test", "max_tokens" => 5, "messages" => []}

      assert {:ok, %Result{response: %{"id" => "msg_1"}}} = Anthropic.call(body, "user-1")
      assert_received {:proxied, "127.0.0.1", "/v1/messages"}
    end
  end
end
