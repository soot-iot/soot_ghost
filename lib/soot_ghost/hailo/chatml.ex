defmodule SootGhost.Hailo.ChatML do
  @moduledoc """
  The Qwen chat format: rendering a conversation into one prompt string, and
  reading the model's reply back into text and tool calls.

  HailoRT's LLM takes a raw prompt, so the whole conversation (system prompt,
  tool definitions, turns and tool results) is rendered into ChatML each time,
  with tools in Qwen's Hermes convention: definitions inside `<tools>` in the
  system message, calls as `<tool_call>{"name": ..., "arguments": ...}</tool_call>`,
  results as `<tool_response>` in a user turn.

  ## Reading what small models actually write

  A 1.7B model does not reliably produce that convention. `parse/2` accepts
  what was observed on the device and what is common from models this size:

    * the closing `</tool_call>` without the opening tag (the usual case on
      Qwen3-1.7B);
    * an opening tag and JSON with no closing tag (the answer was cut off at
      the tag);
    * a reply that is nothing but the JSON object, bare or in a ``` fence;
    * `"parameters"` instead of `"arguments"`, and arguments given as a JSON
      string instead of an object;
    * **a ready-made tool called directly**: `{"name": "note", "arguments":
      {"text": "..."}}` when the only function tools are `lua_run_tool` and
      `lua_eval`. That is the model doing the sensible thing with the list it
      was shown, so it is rewritten to `lua_run_tool(name: "note", arguments:
      ...)` rather than rejected.

  A leading `<think>...</think>` block is dropped, as is everything from the
  first control token on.
  """

  alias ReqLLM.Message.ContentPart

  @control_tokens ["<|im_end|>", "<|im_start|>", "<|endoftext|>"]

  # The closing tag anchors a call; the opening tag is optional.
  @closed_call ~r/(?:<tool_call>)?\s*(\{.*?\})\s*<\/tool_call>/s
  @open_call ~r/<tool_call>\s*(\{.*\})\s*$/s

  @doc "The vocabulary's control tokens, never shown to anyone."
  @spec control_tokens() :: [String.t()]
  def control_tokens, do: @control_tokens

  # ─── rendering ───────────────────────────────────────────────────────

  @doc """
  Renders messages and tool definitions into a prompt ending in an open
  assistant turn. `no_think` is `false`, `:soft` or `:prefill` (see
  `SootGhost.Hailo.Model`).
  """
  @spec render([ReqLLM.Message.t()], [ReqLLM.Tool.t()], false | :soft | :prefill) :: String.t()
  def render(messages, tools, no_think \\ false) do
    {system, rest} = Enum.split_with(messages, &(&1.role == :system))
    system_text = Enum.map_join(system, "\n", &text/1)
    rest = if no_think == :soft, do: soft_switch(rest), else: rest

    system_block(system_text, tools) <>
      Enum.map_join(rest, "", &message/1) <> assistant_open(no_think)
  end

  defp system_block("", []), do: ""

  defp system_block(system_text, tools),
    do: "<|im_start|>system\n" <> system_text <> tools_block(tools) <> "<|im_end|>\n"

  defp message(%{role: :user} = m), do: "<|im_start|>user\n" <> text(m) <> "<|im_end|>\n"

  defp message(%{role: :tool} = m),
    do: "<|im_start|>user\n<tool_response>\n" <> text(m) <> "\n</tool_response><|im_end|>\n"

  defp message(%{role: :assistant} = m) do
    calls = Enum.map_join(m.tool_calls || [], "\n", &tool_call/1)
    inner = [text(m), calls] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
    "<|im_start|>assistant\n" <> inner <> "<|im_end|>\n"
  end

  defp message(_other), do: ""

  defp assistant_open(:prefill), do: "<|im_start|>assistant\n<think>\n\n</think>\n\n"
  defp assistant_open(_other), do: "<|im_start|>assistant\n"

  # Qwen3's soft switch goes at the end of the latest user turn.
  defp soft_switch(messages) do
    case Enum.find_index(Enum.reverse(messages), &(&1.role == :user)) do
      nil ->
        messages

      from_end ->
        index = length(messages) - 1 - from_end
        List.update_at(messages, index, &append_text(&1, " /no_think"))
    end
  end

  defp append_text(%{content: content} = message, suffix) when is_list(content) do
    case Enum.split(content, -1) do
      {init, [%{text: text} = last]} when is_binary(text) ->
        %{message | content: init ++ [%{last | text: text <> suffix}]}

      _ ->
        %{message | content: content ++ [ContentPart.text(String.trim_leading(suffix))]}
    end
  end

  defp append_text(message, _suffix), do: message

  defp tools_block([]), do: ""

  defp tools_block(tools) do
    "\n\n# Tools\n\n" <>
      "You may call one or more functions to assist with the user query.\n\n" <>
      "You are provided with function signatures within <tools></tools> XML tags:\n" <>
      "<tools>\n" <>
      Enum.map_join(tools, "\n", &tool_json/1) <>
      "\n</tools>\n\n" <>
      "For each function call, return a json object with function name and arguments " <>
      "within <tool_call></tool_call> XML tags:\n" <>
      "<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"
  end

  defp tool_json(%ReqLLM.Tool{} = tool) do
    parameters =
      if is_map(tool.parameter_schema), do: tool.parameter_schema, else: %{"type" => "object"}

    Jason.encode!(%{
      "type" => "function",
      "function" => %{
        "name" => tool.name,
        "description" => tool.description,
        "parameters" => parameters
      }
    })
  end

  defp tool_call(%ReqLLM.ToolCall{function: function}) do
    arguments =
      case Jason.decode(Map.get(function, :arguments) || "{}") do
        {:ok, map} -> map
        _ -> %{}
      end

    "<tool_call>\n" <>
      Jason.encode!(%{"name" => Map.get(function, :name), "arguments" => arguments}) <>
      "\n</tool_call>"
  end

  @doc "The text of a message (its text parts joined)."
  @spec text(ReqLLM.Message.t()) :: String.t()
  def text(%{content: content}) when is_list(content) do
    Enum.map_join(content, "", fn
      %{text: text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  def text(_message), do: ""

  # ─── parsing ─────────────────────────────────────────────────────────

  @doc """
  Reads a raw completion: `%{text: String.t() | nil, calls: [{name,
  arguments_map}]}`. `tool_names` are the function tools the model was
  offered; see the module documentation for what is repaired.
  """
  @spec parse(String.t(), [String.t()]) :: %{text: String.t() | nil, calls: [{String.t(), map()}]}
  def parse(raw, tool_names \\ []) do
    body = raw |> strip_think() |> cut_at_control()

    {calls, rest} = tagged_calls(body)

    {calls, rest} =
      case {calls, bare_call(rest)} do
        {[], {:ok, call}} -> {[call], ""}
        _ -> {calls, rest}
      end

    calls = calls |> Enum.map(&repair(&1, tool_names)) |> Enum.reject(&is_nil/1)

    text =
      rest
      |> String.replace(~r/<\/?tool_call>/, "")
      |> String.trim()

    %{text: if(text == "", do: nil, else: text), calls: calls}
  end

  defp tagged_calls(body) do
    case Regex.scan(@closed_call, body, capture: :all_but_first) do
      [] ->
        case Regex.run(@open_call, body, capture: :all_but_first) do
          [json] -> {decode_calls([json]), String.replace(body, @open_call, "")}
          nil -> {[], body}
        end

      matches ->
        {decode_calls(List.flatten(matches)), String.replace(body, @closed_call, "")}
    end
  end

  defp decode_calls(objects) do
    Enum.flat_map(objects, fn json ->
      case decode_call(json) do
        {:ok, call} -> [call]
        :error -> []
      end
    end)
  end

  # A reply that is only a JSON object naming a function, bare or fenced.
  defp bare_call(text) do
    candidate =
      text
      |> String.trim()
      |> String.replace(~r/\A```(?:json)?\s*/, "")
      |> String.replace(~r/\s*```\z/, "")

    if String.starts_with?(candidate, "{"), do: decode_call(candidate), else: :error
  end

  defp decode_call(json) do
    case Jason.decode(json) do
      {:ok, %{"name" => name} = call} when is_binary(name) ->
        {:ok, {name, arguments(Map.get(call, "arguments", Map.get(call, "parameters", %{})))}}

      _ ->
        :error
    end
  end

  defp arguments(map) when is_map(map), do: map

  defp arguments(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp arguments(_other), do: %{}

  # A call to a name that is not a function tool, while `lua_run_tool` is:
  # the model named a ready-made Lua tool directly.
  defp repair({name, arguments}, tool_names) do
    cond do
      tool_names == [] or name in tool_names ->
        {name, arguments}

      "lua_run_tool" in tool_names ->
        {"lua_run_tool", %{"name" => name, "arguments" => arguments}}

      true ->
        {name, arguments}
    end
  end

  @doc "Removes a leading think block, closed or cut off."
  @spec strip_think(String.t()) :: String.t()
  def strip_think(text) do
    text
    |> String.replace(~r/\A\s*<think>.*?<\/think>\s*/s, "")
    |> String.replace(~r/\A\s*<think>.*\z/s, "")
  end

  defp cut_at_control(text) do
    text
    |> String.replace(~r/<\|im_(start|end)\|>.*/s, "")
    |> String.replace("<|endoftext|>", "")
  end
end
