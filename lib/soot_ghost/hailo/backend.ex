defmodule SootGhost.Hailo.Backend do
  @moduledoc """
  An `Epix.Backend` that runs the agent's model on the device's Hailo-10H.

  Ported from `try_hailo`'s `TryHailo.Epix.Backend`. Each model call renders
  the whole conversation into one ChatML prompt (`SootGhost.Hailo.ChatML`),
  generates on a blank device context through `SootGhost.Hailo.LLM`, and reads
  the reply back into an `Epix.Loop.Turn`. Conversation state lives only in
  Epix's context, so nothing bleeds between calls.

  What it adds to the original:

    * **The prompt always fits.** Before generating, the prompt is measured
      with the model's own tokenizer against the window less the room kept
      for the answer (`config.max_tokens`). Too long, and the oldest turns
      before the current one are dropped, then the longest message is cut,
      until it fits; a `{:compaction, ...}` event says so. A 2048-token model
      given 3000 tokens otherwise fails on the device, or worse, answers from
      a silently truncated prompt.
    * **The answer is bounded.** No more than `config.max_tokens` tokens are
      listened to (see `SootGhost.Hailo.LLM` on what stopping means).
    * **Sloppy tool calls are read** (`SootGhost.Hailo.ChatML.parse/2`),
      including a ready-made Lua tool called by its own name.
    * **Cancellation** is honoured between tokens.
    * **A missing model is fetched**: a catalog model whose HEF is not on the
      device is downloaded before the first load.

  As before, a generation that comes back empty (no text, no call) is
  resampled, up to twice; sampling cannot be switched off on these HEFs and
  the small models do sometimes answer nothing.

  Token usage is emitted per generation attempt (`{:usage, usage}`), since
  every attempt is real time on the accelerator.
  """

  @behaviour Epix.Backend

  alias Epix.Abort
  alias Epix.Loop.{Config, Turn}
  alias ReqLLM.Context
  alias ReqLLM.Message.ContentPart
  alias SootGhost.Hailo.{ChatML, LLM, Model, Models}

  @empty_retries 2
  @fit_attempts 8
  # Tokens kept free beyond the answer, for the tokenizer's own framing.
  @margin 16

  @impl Epix.Backend
  def call(%Context{messages: messages}, %Config{} = config, ctx) do
    model = Model.new(config.model)

    with false <- Abort.cancelled?(ctx.abort),
         :ok <- ensure_loaded(model),
         {:ok, prompt} <- fit(messages, config, model, ctx) do
      generate(prompt, config, model, ctx, 0)
    else
      true -> {:error, :cancelled}
      {:error, _} = error -> error
    end
  end

  defp ensure_loaded(%Model{} = model) do
    with :ok <- ensure_file(model), do: LLM.ensure_loaded(model.server, model.hef)
  end

  defp ensure_file(%Model{catalog: nil}), do: :ok

  defp ensure_file(%Model{catalog: entry, hef: hef}) do
    if File.exists?(hef) do
      :ok
    else
      case Models.fetch(entry, dir: Path.dirname(hef)) do
        {:ok, _path} -> :ok
        {:error, reason} -> {:error, {:model_download_failed, reason}}
      end
    end
  end

  # ─── generating ──────────────────────────────────────────────────────

  defp generate(prompt, config, model, ctx, attempt) do
    opts =
      [
        timeout: model.timeout,
        max_tokens: config.max_tokens,
        abort: ctx.abort,
        on_token: &emit_token(&1, ctx.emit)
      ] ++ if(model.params, do: [params: model.params], else: [])

    case LLM.generate(model.server, prompt, opts) do
      {:ok, raw, usage} ->
        if usage != %{}, do: ctx.emit.({:usage, usage})
        turn = %{turn(raw, config.tools) | usage: usage}

        if empty?(turn) and attempt < @empty_retries and not Abort.cancelled?(ctx.abort),
          do: generate(prompt, config, model, ctx, attempt + 1),
          else: {:ok, turn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp empty?(%Turn{tool_calls: [], text: text}), do: text in [nil, ""]
  defp empty?(%Turn{}), do: false

  defp emit_token(token, emit) do
    if token not in ChatML.control_tokens(), do: emit.({:text_delta, token})
    :ok
  end

  @doc false
  # A raw completion as a normalized turn. Public for tests.
  @spec turn(String.t(), [ReqLLM.Tool.t()]) :: Turn.t()
  def turn(raw, tools) do
    %{text: text, calls: calls} = ChatML.parse(raw, Enum.map(tools, & &1.name))

    tool_calls =
      Enum.map(calls, fn {name, arguments} ->
        ReqLLM.ToolCall.new(nil, name, Jason.encode!(arguments))
      end)

    %Turn{
      message: %ReqLLM.Message{
        role: :assistant,
        content: if(text, do: [ContentPart.text(text)], else: []),
        tool_calls: if(tool_calls == [], do: nil, else: tool_calls),
        metadata: %{}
      },
      tool_calls: tool_calls,
      text: text,
      finish_reason: if(tool_calls == [], do: :stop, else: :tool_calls),
      usage: %{}
    }
  end

  # ─── fitting the window ──────────────────────────────────────────────

  defp fit(messages, config, model, ctx) do
    budget = capacity(model) - config.max_tokens - @margin
    prompt = ChatML.render(messages, config.tools, model.no_think)
    before = count(model, prompt)

    case shrink(messages, prompt, before, budget, config, model, @fit_attempts) do
      {:ok, prompt, tokens} ->
        if tokens < before,
          do: ctx.emit.({:compaction, %{reason: :overflow, before: before, after: tokens}})

        {:ok, prompt}

      :error ->
        {:error, :context_overflow}
    end
  end

  defp shrink(_messages, prompt, tokens, budget, _config, _model, _left) when tokens <= budget,
    do: {:ok, prompt, tokens}

  defp shrink(_messages, _prompt, _tokens, _budget, _config, _model, 0), do: :error

  defp shrink(messages, _prompt, tokens, budget, config, model, left) do
    case drop_oldest(messages) || cut_longest(messages, budget / tokens) do
      nil ->
        :error

      smaller ->
        prompt = ChatML.render(smaller, config.tools, model.no_think)
        shrink(smaller, prompt, count(model, prompt), budget, config, model, left - 1)
    end
  end

  # Drop the oldest whole turn before the current one (from one user message
  # up to the next), never the system message and never the current turn, so
  # no tool result is left without its call.
  defp drop_oldest(messages) do
    {system, rest} = Enum.split_while(messages, &(&1.role == :system))

    last_user =
      rest |> Enum.with_index() |> Enum.filter(&(elem(&1, 0).role == :user)) |> List.last()

    case last_user do
      {_message, index} when index > 0 ->
        {old, current} = Enum.split(rest, index)
        [_first | later] = old
        system ++ Enum.drop_while(later, &(&1.role != :user)) ++ current

      _ ->
        nil
    end
  end

  # Nothing left to drop: cut the longest message's text to `ratio` of itself
  # (a little more, to converge), keeping its start and its end.
  defp cut_longest(messages, ratio) do
    {message, index} =
      messages
      |> Enum.with_index()
      |> Enum.max_by(fn {m, _i} -> String.length(ChatML.text(m)) end)

    text = ChatML.text(message)
    keep = trunc(String.length(text) * min(ratio, 1.0) * 0.85)

    if keep < 40 do
      nil
    else
      head = String.slice(text, 0, div(keep * 2, 3))
      tail = String.slice(text, -div(keep, 3), div(keep, 3))
      cut = head <> "\n[...cut to fit...]\n" <> tail
      List.replace_at(messages, index, %{message | content: [ContentPart.text(cut)]})
    end
  end

  defp capacity(%Model{} = model) do
    case LLM.context(model.server) do
      {:ok, %{capacity: capacity}} when is_integer(capacity) and capacity > 0 -> capacity
      _ -> model.context_window
    end
  end

  # The tokenizer's count, or a pessimistic estimate (three bytes a token)
  # when it cannot be asked.
  defp count(%Model{} = model, prompt) do
    case LLM.count_tokens(model.server, prompt) do
      {:ok, tokens} -> tokens
      _ -> div(byte_size(prompt), 3)
    end
  end
end
