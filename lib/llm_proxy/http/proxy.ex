defmodule LLMProxy.HTTP.Proxy do
  @moduledoc """
  Outbound HTTP proxy for provider traffic.

  Set `config :llm_proxy, outbound_proxy: "http://proxy.internal:3128"` to send
  provider requests through an HTTP proxy. HTTPS requests are tunnelled with
  `CONNECT`; plain HTTP requests are forwarded. Credentials in the URL
  (`http://user:pass@proxy.internal:3128`) are sent as a `Proxy-Authorization`
  header.

  Without the setting, LLMProxy uses the `HTTPS_PROXY` variable for HTTPS requests
  and `HTTP_PROXY` for plain HTTP requests, in upper or lower case. Set
  `outbound_proxy: false` to connect directly even when they are set.

  Hosts listed in `outbound_no_proxy`, or in the `NO_PROXY` variable when the
  setting is absent, connect directly. Entries are separated by commas: `*` matches
  every host, `example.com` and `.example.com` match the host and its subdomains,
  and anything else must match the host exactly. A port in an entry is ignored;
  address ranges are not supported.

  ReqLLM streams go through a Finch pool per provider origin, started with the proxy
  before the first stream to it. OpenAI Codex streams over a WebSocket, which cannot use a proxy, so proxied Codex
  streams use server-sent events instead.
  """

  @doc """
  Mint connection options that route a request to `url` through the configured
  proxy, or `[]` when it connects directly.
  """
  @spec conn_opts(String.t() | URI.t() | nil) :: keyword()
  def conn_opts(nil), do: []

  def conn_opts(url) do
    uri = URI.parse(to_string(url))

    with host when is_binary(host) and host != "" <- uri.host,
         false <- excluded?(host, no_proxy()),
         proxy when is_binary(proxy) <- proxy_url(uri.scheme) do
      proxy_conn_opts(proxy)
    else
      _direct -> []
    end
  end

  @doc """
  Adds the proxy for `url` to Req options.

  The proxy goes into `:connect_options` when the options already have them, and
  into the `:finch` pool's `:conn_opts` otherwise, since Req accepts only one of the
  two. Options that name a Finch pool are returned unchanged: the named pool
  decides how it connects.
  """
  @spec put_req_options(keyword(), String.t() | URI.t() | nil) :: keyword()
  def put_req_options(opts, url) do
    case conn_opts(url) do
      [] -> opts
      conn_opts -> merge_req_options(opts, conn_opts)
    end
  end

  defp merge_req_options(opts, conn_opts) do
    cond do
      Keyword.has_key?(opts, :connect_options) ->
        Keyword.update!(opts, :connect_options, &Keyword.merge(&1, conn_opts))

      Keyword.has_key?(Keyword.get(opts, :finch, []), :name) ->
        opts

      true ->
        Keyword.update(opts, :finch, [conn_opts: conn_opts], fn finch ->
          Keyword.update(finch, :conn_opts, conn_opts, &Keyword.merge(&1, conn_opts))
        end)
    end
  end

  @doc """
  Makes ReqLLM streams to `url` go through the proxy.

  ReqLLM streams through its own Finch instance and has no per-request pool option,
  but Finch keeps one pool per origin. Before the first stream to a proxied origin,
  this starts that origin's pool with ReqLLM's pool settings and the proxy's
  connection options. A pool already running for the origin is left as it is, and
  serves every ReqLLM request to that origin in the VM.
  """
  @spec prepare_req_llm_stream(String.t() | URI.t() | nil) :: :ok
  def prepare_req_llm_stream(url) do
    case conn_opts(url) do
      [] ->
        :ok

      conn_opts ->
        pool_opts =
          ReqLLM.Application.get_finch_config()
          |> Keyword.get(:pools, %{})
          |> Map.get(:default, [])
          |> Keyword.update(:conn_opts, conn_opts, &Keyword.merge(&1, conn_opts))

        Finch.start_pool(
          ReqLLM.Application.finch_name(),
          Finch.Pool.new(to_string(url)),
          pool_opts
        )
    end
  end

  @doc "Whether a request to `url` goes through a proxy."
  @spec proxied?(String.t() | URI.t() | nil) :: boolean()
  def proxied?(url), do: conn_opts(url) != []

  defp excluded?(host, entries) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]") |> String.downcase()
    Enum.any?(entries, &matches?(host, &1))
  end

  defp matches?(_host, "*"), do: true

  defp matches?(host, entry) do
    domain = entry |> String.trim_leading("*") |> String.trim_leading(".")
    host == domain or String.ends_with?(host, "." <> domain)
  end

  defp proxy_url(scheme) do
    case Application.get_env(:llm_proxy, :outbound_proxy) do
      false -> nil
      nil -> env_proxy(scheme)
      url when is_binary(url) -> blank_to_nil(url)
    end
  end

  defp env_proxy("https"), do: env(["HTTPS_PROXY", "https_proxy"])
  defp env_proxy("http"), do: env(["HTTP_PROXY", "http_proxy"])
  defp env_proxy(_scheme), do: nil

  defp no_proxy do
    case Application.get_env(:llm_proxy, :outbound_no_proxy) do
      nil -> env(["NO_PROXY", "no_proxy"]) |> split_entries()
      entries when is_list(entries) -> Enum.flat_map(entries, &split_entries/1)
      entries when is_binary(entries) -> split_entries(entries)
    end
  end

  defp split_entries(nil), do: []

  defp split_entries(entries) do
    entries
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> String.trim() |> strip_port() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  defp strip_port("[" <> entry), do: entry |> String.split("]", parts: 2) |> hd()

  defp strip_port(entry) do
    case String.split(entry, ":") do
      [host, _port] -> host
      _host_or_ipv6 -> entry
    end
  end

  defp env(names), do: Enum.find_value(names, &blank_to_nil(System.get_env(&1)))

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp proxy_conn_opts(url) do
    uri = url |> with_scheme() |> URI.parse()

    unless uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" do
      raise ArgumentError,
            "outbound proxy must be an http:// or https:// URL, got: #{inspect(redact(uri))}"
    end

    [proxy: {String.to_existing_atom(uri.scheme), uri.host, uri.port, []}] ++
      proxy_headers(uri.userinfo)
  end

  defp with_scheme(url) do
    if String.contains?(url, "://"), do: url, else: "http://" <> url
  end

  defp proxy_headers(nil), do: []

  defp proxy_headers(userinfo) do
    [proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64(URI.decode(userinfo))}]]
  end

  defp redact(%URI{userinfo: nil} = uri), do: URI.to_string(uri)
  defp redact(uri), do: URI.to_string(%{uri | userinfo: "***"})
end
