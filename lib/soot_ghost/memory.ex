defmodule SootGhost.Memory do
  @moduledoc """
  What the agent knows from before this wake. Deliberately tiny.

  The conversation is thrown away after every wake (a 2048-token window does
  not hold two), so everything the agent carries forward is here, and all of it
  is rendered into every wake prompt:

    * **notes** — facts the agent chose to keep (`ghost.note(text)` from Lua,
      or the `note` tool). A ring of at most `:max_notes`, each cut to
      `:note_chars`. The agent can drop one with `ghost.forget(n)`.
    * **outcomes** — its own one-line answer from each of the last
      `:max_outcomes` wakes, so it does not redo what it just did.

  Pure data. `SootGhost.Brain` owns it and, when given a `:memory_path`, writes
  it to disk after a wake that changed the notes (never per token or per
  event: this sits on flash).
  """

  defstruct notes: [],
            outcomes: [],
            wake: 0,
            max_notes: 8,
            note_chars: 160,
            max_outcomes: 3,
            outcome_chars: 160

  @type note :: %{at: DateTime.t(), text: String.t()}
  @type outcome :: %{wake: pos_integer(), text: String.t()}
  @type t :: %__MODULE__{
          notes: [note()],
          outcomes: [outcome()],
          wake: non_neg_integer(),
          max_notes: pos_integer(),
          note_chars: pos_integer(),
          max_outcomes: non_neg_integer(),
          outcome_chars: pos_integer()
        }

  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    struct(
      __MODULE__,
      Keyword.take(opts, [:max_notes, :note_chars, :max_outcomes, :outcome_chars])
    )
  end

  @doc "Keeps a note, dropping the oldest when over `:max_notes`. Blank text is ignored."
  @spec note(t(), String.t(), DateTime.t()) :: t()
  def note(%__MODULE__{} = memory, text, at \\ DateTime.utc_now()) when is_binary(text) do
    case clip(text, memory.note_chars) do
      "" ->
        memory

      text ->
        %{memory | notes: Enum.take(memory.notes ++ [%{at: at, text: text}], -memory.max_notes)}
    end
  end

  @doc "Drops note number `index` (1-based, as listed in the prompt)."
  @spec forget(t(), pos_integer()) :: t()
  def forget(%__MODULE__{} = memory, index) when is_integer(index) and index > 0,
    do: %{memory | notes: List.delete_at(memory.notes, index - 1)}

  def forget(%__MODULE__{} = memory, _index), do: memory

  @doc "Starts the next wake and returns its number."
  @spec begin_wake(t()) :: {pos_integer(), t()}
  def begin_wake(%__MODULE__{wake: wake} = memory), do: {wake + 1, %{memory | wake: wake + 1}}

  @doc "Records what the agent said at the end of wake `wake`."
  @spec outcome(t(), pos_integer(), String.t() | nil) :: t()
  def outcome(%__MODULE__{} = memory, wake, text) do
    case clip(text || "", memory.outcome_chars) do
      "" ->
        memory

      text ->
        outcomes = Enum.take(memory.outcomes ++ [%{wake: wake, text: text}], -memory.max_outcomes)
        %{memory | outcomes: outcomes}
    end
  end

  @doc "What survives a restart, as JSON: the notes and the wake counter."
  @spec dump(t()) :: binary()
  def dump(%__MODULE__{notes: notes, wake: wake}) do
    Jason.encode!(%{
      "v" => 1,
      "wake" => wake,
      "notes" => Enum.map(notes, &%{"at" => DateTime.to_iso8601(&1.at), "text" => &1.text})
    })
  end

  @doc "Restores `dump/1` output into `memory`; anything unreadable is ignored."
  @spec load(t(), binary()) :: t()
  def load(%__MODULE__{} = memory, binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, %{"v" => 1, "notes" => notes, "wake" => wake}}
      when is_list(notes) and is_integer(wake) ->
        notes =
          for %{"at" => at, "text" => text} <- notes,
              is_binary(text),
              {:ok, at, _offset} <- [DateTime.from_iso8601(to_string(at))],
              do: %{at: at, text: clip(text, memory.note_chars)}

        %{memory | notes: Enum.take(notes, -memory.max_notes), wake: max(wake, 0)}

      _other ->
        memory
    end
  end

  @doc "One line, whitespace collapsed, at most `max` characters."
  @spec clip(String.t(), pos_integer()) :: String.t()
  def clip(text, max) when is_binary(text) do
    text = text |> String.split() |> Enum.join(" ")
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end
end
