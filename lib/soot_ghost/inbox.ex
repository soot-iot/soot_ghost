defmodule SootGhost.Inbox do
  @moduledoc """
  The bounded queue of things that happened, waiting for the agent's next wake.

  A device produces events faster than a small model can think about them (one
  wake on a Hailo-10H takes from seconds to minutes), and the model can only
  read a handful per wake. So the inbox is small and lossy by design:

    * it holds at most `:limit` events; when full, the **oldest** is dropped and
      counted, so the agent is told "3 older events were dropped" rather than
      silently missing them;
    * an event with a `:key` replaces a queued event with the same key and
      counts the repeats, so a flapping MQTT connection is one line
      ("mqtt disconnected (x7)"), not seven.

  Pure data; `SootGhost.Brain` owns one.
  """

  alias SootGhost.Inbox.Event

  defmodule Event do
    @moduledoc """
    One thing that happened.

      * `:kind`  — a short word for what sort of thing: `"command"`, `"health"`,
        `"mqtt"`, `"tick"`, ...
      * `:text`  — one line for the model.
      * `:data`  — optional detail (a JSON-able term), shown after the text.
      * `:key`   — optional; events with the same key are coalesced.
      * `:count` — how many times it happened while queued.
      * `:at`    — when it (last) happened.
    """
    @enforce_keys [:kind, :text, :at]
    defstruct [:kind, :text, :data, :key, :at, count: 1]

    @type t :: %__MODULE__{
            kind: String.t(),
            text: String.t(),
            data: term(),
            key: term(),
            at: DateTime.t(),
            count: pos_integer()
          }
  end

  defstruct limit: 16, events: [], dropped: 0

  @type t :: %__MODULE__{limit: pos_integer(), events: [Event.t()], dropped: non_neg_integer()}

  @spec new(pos_integer()) :: t()
  def new(limit \\ 16) when is_integer(limit) and limit > 0, do: %__MODULE__{limit: limit}

  @doc "Builds an event. `opts`: `:data`, `:key`, `:at`."
  @spec event(atom() | String.t(), String.t(), keyword()) :: Event.t()
  def event(kind, text, opts \\ []) when is_binary(text) do
    %Event{
      kind: to_string(kind),
      text: text,
      data: opts[:data],
      key: opts[:key],
      at: opts[:at] || DateTime.utc_now()
    }
  end

  @doc "Queues an event, coalescing on `:key` and dropping the oldest when full."
  @spec push(t(), Event.t()) :: t()
  def push(%__MODULE__{} = inbox, %Event{key: nil} = event), do: append(inbox, event)

  def push(%__MODULE__{events: events} = inbox, %Event{key: key} = event) do
    case Enum.split_with(events, &(&1.key == key)) do
      {[], _rest} -> append(inbox, event)
      {[old | _], rest} -> %{inbox | events: rest ++ [%{event | count: old.count + event.count}]}
    end
  end

  defp append(%__MODULE__{events: events, limit: limit} = inbox, event) do
    events = events ++ [event]
    over = length(events) - limit

    if over > 0,
      do: %{inbox | events: Enum.drop(events, over), dropped: inbox.dropped + over},
      else: %{inbox | events: events}
  end

  @doc """
  Takes up to `max` events, oldest first: `{events, dropped, inbox}`. `dropped`
  is how many were lost since the last take; the counter is reset.
  """
  @spec take(t(), pos_integer()) :: {[Event.t()], non_neg_integer(), t()}
  def take(%__MODULE__{events: events, dropped: dropped} = inbox, max) do
    {taken, rest} = Enum.split(events, max)
    {taken, dropped, %{inbox | events: rest, dropped: 0}}
  end

  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{events: events}), do: events == []

  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{events: events}), do: length(events)
end
