defmodule LLMProxy.HTTP do
  @moduledoc """
  Req client factory that applies LLMProxy's HTTP instrumentation and test plug configuration.
  """

  import Plug.Conn

  alias LLMProxy.HTTP.Proxy

  def request_meta(conn, request_id, route) do
    %{method: conn.method, path: conn.request_path, request_id: request_id, route: route}
  end

  def send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  def new(opts) do
    opts
    |> Proxy.put_req_options(opts[:url])
    |> maybe_put_test_plug()
    |> Req.new()
    |> OpentelemetryReq.attach()
  end

  @doc """
  Sends a streaming POST and returns a response whose body any process can read.

  With `into: :self`, Req delivers body chunks to the mailbox of the process that made
  the request, and only that process may read them. Streaming endpoints read upstream
  bodies in a heartbeat worker, so the request runs in a relay process instead:

    * a 200 response's body is a stream of chunks, pulled from the relay one at a time;
    * any other status is read whole and decoded like a regular Req response, so error
      handling sees the provider's error body.

  The relay stops, cancelling the upstream request, when the stream is halted or when
  the calling or reading process exits.
  """
  @spec stream_post(Req.Request.t(), term()) :: {:ok, Req.Response.t()} | {:error, Exception.t()}
  def stream_post(req, body) do
    caller = self()
    ref = make_ref()
    callers = [caller | Process.get(:"$callers", [])]
    ctx = OpenTelemetry.Ctx.get_current()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        OpenTelemetry.Ctx.attach(ctx)
        relay(req, body, caller, ref)
      end)

    receive do
      {^ref, :response, response} ->
        Process.demonitor(monitor, [:flush])
        {:ok, response}

      {^ref, :error, exception} ->
        Process.demonitor(monitor, [:flush])
        {:error, exception}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, %RuntimeError{message: "upstream request exited: #{inspect(reason)}"}}
    end
  end

  defp relay(req, body, caller, ref) do
    caller_monitor = Process.monitor(caller)

    case Req.post(req, json: body, into: :self) do
      {:ok, %{status: 200} = response} ->
        send(caller, {ref, :response, %{response | body: relayed_body(self(), ref)}})

        forward(response.body, %{
          ref: ref,
          caller: caller_monitor,
          reader: nil,
          reader_monitor: nil
        })

      {:ok, response} ->
        {_req, response} =
          Req.Steps.decode_body({req, %{response | body: read_whole_body(response)}})

        send(caller, {ref, :response, response})

      {:error, exception} ->
        send(caller, {ref, :error, exception})
    end
  end

  defp read_whole_body(%{body: %Req.Response.Async{} = body}), do: Enum.join(body)
  defp read_whole_body(%{body: body}), do: body

  # Each chunk waits for the reader to ask for it, so a slow client never makes the
  # relay buffer more than one chunk. Halting the enumeration cancels the request.
  defp forward(body, state) do
    outcome =
      try do
        Enum.reduce_while(body, {:done, state}, fn chunk, {:done, state} ->
          case await_reader(state) do
            {:next, reader, state} ->
              send(reader, {state.ref, :chunk, chunk})
              {:cont, {:done, state}}

            :stop ->
              {:halt, :stopped}
          end
        end)
      catch
        :error, reason -> {{:error, Exception.normalize(:error, reason, __STACKTRACE__)}, state}
      end

    with {result, state} <- outcome,
         {:next, reader, _state} <- await_reader(state) do
      send(reader, finish_message(state.ref, result))
    end
  end

  defp finish_message(ref, :done), do: {ref, :done}
  defp finish_message(ref, {:error, exception}), do: {ref, :error, exception}

  defp await_reader(%{ref: ref, caller: caller, reader_monitor: reader_monitor} = state) do
    receive do
      {^ref, :next, reader} -> {:next, reader, watch_reader(state, reader)}
      {^ref, :cancel} -> :stop
      {:DOWN, ^caller, :process, _pid, _reason} -> :stop
      {:DOWN, ^reader_monitor, :process, _pid, _reason} -> :stop
    end
  end

  defp watch_reader(%{reader: reader} = state, reader), do: state

  defp watch_reader(state, reader) do
    if state.reader_monitor, do: Process.demonitor(state.reader_monitor, [:flush])
    %{state | reader: reader, reader_monitor: Process.monitor(reader)}
  end

  defp relayed_body(relay, ref) do
    Stream.resource(
      fn -> Process.monitor(relay) end,
      fn monitor ->
        send(relay, {ref, :next, self()})

        receive do
          {^ref, :chunk, chunk} ->
            {[chunk], monitor}

          {^ref, :done} ->
            {:halt, monitor}

          {^ref, :error, exception} ->
            raise exception

          {:DOWN, ^monitor, :process, _pid, reason} ->
            raise "upstream stream relay exited: #{inspect(reason)}"
        end
      end,
      fn monitor ->
        Process.demonitor(monitor, [:flush])
        send(relay, {ref, :cancel})
      end
    )
  end

  defp maybe_put_test_plug(opts) do
    case Application.get_env(:llm_proxy, :req_plug) do
      nil -> opts
      plug -> Keyword.put_new(opts, :plug, plug)
    end
  end
end
