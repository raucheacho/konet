defmodule Konet.Metrics do
  @moduledoc """
  Connection, message and refusal counters, the per-second message rate, and how
  long messages take to handle.

  Connections are counted by **monitoring the socket process**, not by pairing
  an increment with a decrement somewhere else. The pairing is what used to be
  wrong: the increment fired once per socket in `KonetWeb.UserSocket.connect/3`
  while the decrement fired once per *channel* in `RoomChannel.terminate/2`, so
  a client joining three rooms decremented three times and the gauge drifted to
  zero on any multi-channel workload.

  A monitor cannot drift: the socket process going away is the event, whether it
  left cleanly, crashed, or was killed.

  Messages are counted **without this process**. `message_sent/0` runs on every
  binary frame — fifty times a second per sender — and used to be a cast to
  this one GenServer, the same single serialization point `KONET_LOG_BROADCASTS`
  exists to avoid for `Konet.LogBuffer`. It is now an `:ets.update_counter/4`
  on a table owned by `Konet.Tables`, with decentralized counters, so callers
  never wait on each other or on a mailbox; the per-second rate is the
  difference between two reads of that total. Refusals and durations are kept the
  same way.

  A duration covers what the channel does with one message, from checking it to
  handing it to every member's connection. It is a histogram rather than a
  quantile because histograms can be added up and windowed by Prometheus, where
  a p99 since boot would hide any incident.
  """
  use GenServer

  @table :konet_metrics

  # Upper bounds in seconds. Fine under a millisecond, where a healthy server is.
  @duration_bounds {0.00005, 0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005, 0.01, 0.025, 0.05,
                    0.1, 0.25, 0.5, 1.0}
  @bounds_count tuple_size(@duration_bounds)

  defstruct connections: 0,
            messages_total: 0,
            messages_rate: 0,
            started_at: nil

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %__MODULE__{started_at: DateTime.utc_now()},
      name: __MODULE__
    )
  end

  @doc """
  Registers an open connection, owned by `pid` (the socket transport process).

  The count drops when that process dies, so there is no matching
  `connection_closed` to forget to call.
  """
  def connection_opened(pid \\ self()), do: GenServer.cast(__MODULE__, {:connection_opened, pid})

  def message_sent, do: increment(:messages_total, 1)

  @doc """
  Counts something the server refused. `on` is `:connect`, `:join`, `:message` or
  `:binary`; `reason` is the one the client is given.
  """
  def refused(on, reason), do: increment({:refused, on, reason}, 1)

  @doc "Refusals since boot, as `%{{on, reason} => count}`."
  def refusals do
    for [on, reason, count] <- :ets.match(@table, {{:refused, :"$1", :"$2"}, :"$3"}),
        into: %{},
        do: {{on, reason}, count}
  end

  @doc "Starts timing messages, from the event Phoenix emits after each one."
  def attach do
    :telemetry.attach(
      __MODULE__,
      [:phoenix, :channel_handled_in],
      &__MODULE__.message_handled/4,
      nil
    )
  end

  @doc false
  def message_handled(_event, %{duration: duration}, %{params: params}, _config) do
    kind = if match?({:binary, _}, params), do: :binary, else: :message
    seconds = System.convert_time_unit(duration, :native, :microsecond) / 1_000_000
    increment({:duration, kind, bucket(seconds, 0)}, 1)
    increment({:duration_sum, kind}, duration)
  end

  @doc """
  Durations since boot by kind, `:message` or `:binary`: `buckets` are cumulative
  `{upper_bound, count}` pairs ending with `"+Inf"`, `sum` is in seconds.
  """
  def durations do
    for kind <- [:message, :binary], into: %{} do
      bounds = Tuple.to_list(@duration_bounds) ++ ["+Inf"]

      {buckets, _total} =
        bounds
        |> Enum.with_index()
        |> Enum.map_reduce(0, fn {bound, index}, total ->
          total = total + value({:duration, kind, index})
          {{bound, total}, total}
        end)

      sum = System.convert_time_unit(value({:duration_sum, kind}), :native, :microsecond)
      {kind, %{buckets: buckets, sum: sum / 1_000_000}}
    end
  end

  defp bucket(_seconds, @bounds_count), do: @bounds_count

  defp bucket(seconds, index) do
    if seconds <= elem(@duration_bounds, index), do: index, else: bucket(seconds, index + 1)
  end

  def get, do: GenServer.call(__MODULE__, :get)

  defp increment(key, by) do
    :ets.update_counter(@table, key, {2, by}, {key, 0})
    :ok
  end

  defp value(key) do
    case :ets.lookup(@table, key) do
      [{_, n}] -> n
      [] -> 0
    end
  end

  defp messages_total, do: value(:messages_total)

  @impl true
  def init(state) do
    :timer.send_interval(1_000, :compute_rate)
    {:ok, %{metrics: %{state | messages_total: messages_total()}, monitors: %{}}}
  end

  @impl true
  def handle_cast({:connection_opened, pid}, %{metrics: metrics, monitors: monitors} = state) do
    # A socket that somehow registers twice must still count once, or the gauge
    # is back to being a pairing problem.
    if Map.has_key?(monitors, pid) do
      {:noreply, state}
    else
      ref = Process.monitor(pid)
      new_metrics = %{metrics | connections: metrics.connections + 1}
      broadcast_update(new_metrics)
      {:noreply, %{state | metrics: new_metrics, monitors: Map.put(monitors, pid, ref)}}
    end
  end

  @impl true
  def handle_call(:get, _from, %{metrics: metrics} = state) do
    {:reply, %{metrics | messages_total: messages_total()}, state}
  end

  @impl true
  def handle_info(
        {:DOWN, _ref, :process, pid, _reason},
        %{metrics: metrics, monitors: monitors} = state
      ) do
    case Map.pop(monitors, pid) do
      {nil, _} ->
        {:noreply, state}

      {_ref, remaining} ->
        new_metrics = %{metrics | connections: max(0, metrics.connections - 1)}
        broadcast_update(new_metrics)
        {:noreply, %{state | metrics: new_metrics, monitors: remaining}}
    end
  end

  def handle_info(:compute_rate, %{metrics: metrics} = state) do
    total = messages_total()

    new_metrics = %{
      metrics
      | messages_rate: max(0, total - metrics.messages_total),
        messages_total: total
    }

    Phoenix.PubSub.broadcast(Konet.PubSub, "studio:metrics", {:metrics_update, new_metrics})
    {:noreply, %{state | metrics: new_metrics}}
  end

  # Pushes the connection-count change to the Studio without touching the
  # message total: the rate is the difference between two :compute_rate reads,
  # and advancing it here would corrupt the msg/s rate.
  defp broadcast_update(metrics) do
    Phoenix.PubSub.broadcast(Konet.PubSub, "studio:metrics", {:metrics_update, metrics})
  end
end
