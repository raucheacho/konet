defmodule Konet.History do
  @moduledoc """
  Optional per-room replay buffer: keeps the last N broadcast messages of each
  room in memory, so a late joiner receives recent context and a member coming
  back from a network cut receives exactly what it missed, in a single
  `konet:history` push right after joining.

  Off by default (`KONET_HISTORY_LIMIT=0`). This is deliberately not durable
  storage — everything lives in ETS and is lost on restart. It exists so an
  agent/backend can broadcast into an empty room and a client connecting a few
  seconds later still sees it, without Konet growing a database.

  ## Positions

  Every message of a room gets the next number of that room, and members receive
  it with its position, `"<epoch>:<number>"`. A client that rejoins sends back
  the last one it saw. The epoch is drawn when the room's row is created, so a
  position from before a restart is recognised as unknown instead of being
  compared with numbers that started again from zero.

  A position is only worth something if members see messages in the order of
  their numbers: a client that received 6 before 5 would resume after 6 and
  never learn of 5. So the process that numbers a message also fans it out. That
  process would be the bottleneck of the whole server if there were one, so
  rooms are spread over a partition per scheduler.

  ## Expiry

  Messages expire on age rather than on the room emptying, because outliving the
  room is the whole point: dropping a room's buffer when its last member leaves
  would delete exactly the messages a late joiner came for. `KONET_HISTORY_TTL`
  bounds how long that can go on. The row itself, which is what makes positions
  comparable, stays as long as the room has members and for one TTL after that:
  someone returning to a quiet room must hear "you missed nothing", not "unknown
  position".
  """
  use GenServer

  alias Konet.ChannelRegistry

  defmodule Message do
    @moduledoc """
    A broadcast payload with its position. `KonetWeb.Serializer` writes the
    position beside the payload; anything else encoding it sees the payload alone.
    """
    @enforce_keys [:position, :payload]
    defstruct [:position, :payload]

    defimpl Jason.Encoder do
      def encode(message, opts), do: Jason.Encode.map(message.payload, opts)
    end
  end

  # Row: {room_id, partition, epoch, number, entries, written_at, occupied_at}.
  # `entries` is a list of {number, message}, newest first.
  @table :konet_history
  @entries 5
  @occupied_at 7

  @default_ttl_seconds 900
  @sweep_every_ms 60_000

  def child_spec(_opts) do
    PartitionSupervisor.child_spec(
      name: __MODULE__,
      child_spec: %{id: __MODULE__, start: {__MODULE__, :start_link, []}},
      with_arguments: fn [], partition -> [partition] end
    )
  end

  def start_link(partition), do: GenServer.start_link(__MODULE__, partition)

  def limit, do: Application.get_env(:konet, :history_limit, 0)

  def enabled?, do: limit() > 0

  @doc "How long a room's messages outlive the last of them, in seconds."
  def ttl_seconds, do: Application.get_env(:konet, :history_ttl_seconds, @default_ttl_seconds)

  @doc """
  Numbers and keeps a message, then hands it to `deliver` as a `Message`, in the
  order of the numbers. Returns once it is delivered.
  """
  def record(room_id, event, payload, deliver),
    do: call(room_id, {:record, room_id, event, payload, deliver})

  @doc """
  What a member joining the room should receive.

  With the `position` of the last message it saw, `recovered: true` means
  `messages` is everything since, possibly nothing. Otherwise — no position, one
  from another epoch, or more missed than the buffer holds — `messages` is the
  whole buffer, oldest first.
  """
  def replay(room_id, position), do: call(room_id, {:replay, room_id, position})

  @doc "Drops a room's buffer and its numbering. Used by tests."
  def forget(room_id), do: :ets.delete(@table, room_id)

  # No timeout: a caller that gave up would take its channel down with it, when
  # waiting is the back-pressure an overloaded room needs.
  defp call(room_id, request),
    do: GenServer.call({:via, PartitionSupervisor, {__MODULE__, room_id}}, request, :infinity)

  # Table owned by Konet.Tables — see the note there.
  @impl true
  def init(partition) do
    schedule_sweep()
    {:ok, partition}
  end

  @impl true
  def handle_call({:record, room_id, event, payload, deliver}, _from, partition) do
    {epoch, last, entries, occupied_at} = room(room_id)
    number = last + 1

    message = %{
      event: event,
      payload: payload,
      timestamp: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    entries = Enum.take([{number, message} | entries], limit())
    :ets.insert(@table, {room_id, partition, epoch, number, entries, now_ms(), occupied_at})

    deliver.(%Message{position: position(epoch, number), payload: payload})
    {:reply, :ok, partition}
  end

  def handle_call({:replay, room_id, since}, _from, partition) do
    {epoch, last, entries, occupied_at} = room(room_id)
    # Created even when empty: the member needs a position to come back with.
    :ets.insert_new(@table, {room_id, partition, epoch, last, entries, now_ms(), occupied_at})

    {recovered, entries} =
      case missed(entries, last, number_in(since, epoch)) do
        {:ok, missed} -> {true, missed}
        :unknown -> {false, entries}
      end

    replay = %{
      messages: entries |> Enum.map(&elem(&1, 1)) |> Enum.reverse(),
      position: position(epoch, last),
      recovered: recovered
    }

    {:reply, replay, partition}
  end

  @impl true
  def handle_info(:sweep, partition) do
    now = now_ms()
    # =< rather than <, so a TTL of 0 still evicts a room written in the current
    # millisecond instead of silently keeping everything.
    cutoff = now - ttl_seconds() * 1_000

    rows = [{{:"$1", partition, :_, :_, :_, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}]

    for {room_id, written_at, occupied_at} <- :ets.select(@table, rows) do
      if written_at <= cutoff, do: :ets.update_element(@table, room_id, {@entries, []})

      cond do
        ChannelRegistry.occupied?(room_id) ->
          :ets.update_element(@table, room_id, {@occupied_at, now})

        max(written_at, occupied_at) <= cutoff ->
          :ets.delete(@table, room_id)

        true ->
          :ok
      end
    end

    schedule_sweep()
    {:noreply, partition}
  end

  defp room(room_id) do
    case :ets.lookup(@table, room_id) do
      [{_, _, epoch, number, entries, _, occupied_at}] -> {epoch, number, entries, occupied_at}
      [] -> {new_epoch(), 0, [], now_ms()}
    end
  end

  # The entries after `since`, if the buffer still goes back that far.
  defp missed(entries, last, since) when is_integer(since) and since in 0..last//1 do
    missed = Enum.take_while(entries, fn {number, _} -> number > since end)
    if length(missed) == last - since, do: {:ok, missed}, else: :unknown
  end

  defp missed(_entries, _last, _since), do: :unknown

  defp position(epoch, number), do: "#{epoch}:#{number}"

  # The number of a position, if it belongs to this epoch. It comes from a
  # client, so anything else is simply unknown.
  defp number_in(position, epoch) when is_binary(position) do
    with [^epoch, digits] <- String.split(position, ":", parts: 2),
         {number, ""} <- Integer.parse(digits) do
      number
    else
      _ -> nil
    end
  end

  defp number_in(_position, _epoch), do: nil

  defp new_epoch, do: :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)
  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_every_ms)
  defp now_ms, do: System.monotonic_time(:millisecond)
end
