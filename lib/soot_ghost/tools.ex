defmodule SootGhost.Tools do
  @moduledoc """
  The device's operations as ready-made Lua tools, and the function-calling
  tools the model is offered.

  ## Ready-made Lua tools

  Epix lets a model define a Lua tool once and run it by name. The ghost
  starts every wake with a set already defined, generated from what the
  device offers at that moment (`SootGhost.Device.describe/1`):

    * one per backend action in the contract bundle, `action_<name>(payload)`;
    * `report(stream, row)`, `measure(stream, values)`, `publish(topic,
      payload)`, `shadow_get()`, `shadow_report(key, value)`, `health()` and
      `describe()`, each only when the device has something for it;
    * `note(text)` and `wake_in(seconds, reason)` for the agent itself.

  Each is one line of Lua over the `soot` / `ghost` tables, so the model can
  either run one by name (`lua_run_tool`) or compose the same calls in a
  script (`lua_eval`), and define tools of its own on top.

  ## Profiles

  Tool schemas cost context. `specs/1` picks what the model is offered:

    * `:embedded` — `lua_run_tool` and `lua_eval` only, with short
      descriptions. Two schemas, about 150 tokens. For the on-device model.
    * `:full` — everything Epix has (`Epix.Tools.specs/0`). For a hosted
      model with room to define tools and use storage.
  """

  alias Epix.Lua.Sandbox
  alias ReqLLM.Tool

  @type definition :: %{
          name: String.t(),
          description: String.t(),
          params: [String.t()],
          code: String.t()
        }

  @doc """
  The Lua tools for a device description. `hidden_streams` are streams not to
  mention (the ghost's own activity stream).
  """
  @spec definitions(SootGhost.Device.description() | nil, [String.t()]) :: [definition()]
  def definitions(description, hidden_streams \\ [])

  def definitions(nil, _hidden), do: self_tools()

  def definitions(description, hidden_streams) do
    streams = Enum.reject(description.streams, &(&1.name in hidden_streams))
    immediate = for %{mode: :immediate, name: name} <- streams, do: name
    outbound = for %{direction: d, name: name} <- description.topics, d != :inbound, do: name
    shadow = description.shadow

    Enum.concat([
      action_tools(description.actions),
      when_any(immediate, fn names ->
        tool(
          "report",
          "Send one telemetry row. Streams: #{list(names)}.",
          ["stream", "row"],
          "return soot.report(stream, row)"
        )
      end),
      when_any(Enum.map(streams, & &1.name), fn names ->
        tool(
          "measure",
          "Record numeric measurements. Streams: #{list(names)}.",
          ["stream", "values"],
          "return soot.measure(stream, values)"
        )
      end),
      when_any(outbound, fn names ->
        tool(
          "publish",
          "Publish a payload on a topic. Topics: #{list(names)}.",
          ["topic", "payload"],
          "return soot.publish(topic, payload)"
        )
      end),
      if(shadow,
        do: [
          tool(
            "shadow_get",
            "Read the device's reported shadow state.",
            [],
            "return soot.shadow()"
          )
        ],
        else: []
      ),
      when_any((shadow && shadow.reported) || [], fn keys ->
        tool(
          "shadow_report",
          "Set a reported shadow attribute. Keys: #{list(keys)}.",
          ["key", "value"],
          "return soot.shadow_report(key, value)"
        )
      end),
      [
        tool(
          "health",
          "Read the device's health level and findings.",
          [],
          "return soot.health()"
        ),
        tool(
          "describe",
          "List the device's actions, streams, topics and shadow.",
          [],
          "return soot.describe()"
        )
      ],
      self_tools()
    ])
  end

  defp self_tools do
    [
      tool(
        "note",
        "Remember one short fact for later wakes.",
        ["text"],
        "return ghost.note(text)"
      ),
      tool(
        "wake_in",
        "Wake yourself again after some seconds.",
        ["seconds", "reason"],
        "return ghost.wake_in(seconds, reason)"
      )
    ]
  end

  defp action_tools(actions) do
    for %{name: name} <- actions do
      tool(
        "action_" <> identifier(name),
        "Call the backend action #{inspect(name)}.",
        ["payload"],
        "return soot.call(#{lua_string(name)}, payload)"
      )
    end
  end

  defp when_any([], _fun), do: []
  defp when_any(names, fun), do: [fun.(names)]

  defp tool(name, description, params, code),
    do: %{name: name, description: description, params: params, code: code}

  defp list(names), do: Enum.join(names, ", ")

  defp identifier(name), do: String.replace(name, ~r/[^a-zA-Z0-9_]/, "_")

  defp lua_string(text) do
    escaped = text |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    "\"" <> String.replace(escaped, "\n", "\\n") <> "\""
  end

  @doc """
  Defines `definitions` in `sandbox`, replacing any of the same name. Tools
  the model defined itself are left alone. Returns the definitions that did
  not compile (there should be none).
  """
  @spec sync(GenServer.server(), [definition()]) :: [{String.t(), String.t()}]
  def sync(sandbox, definitions) do
    for %{name: name} = d <- definitions,
        {:error, message} <- [Sandbox.define_tool(sandbox, name, d.description, d.params, d.code)],
        do: {name, message}
  end

  @doc "The function-calling tools offered to the model for a profile."
  @spec specs(:embedded | :full) :: [Tool.t()]
  def specs(:full), do: Epix.Tools.specs()

  def specs(:embedded) do
    [
      Tool.new!(
        name: "lua_run_tool",
        description: "Run one of the ready-made tools by name.",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{
            "name" => %{"type" => "string", "description" => "Tool name."},
            "arguments" => %{"type" => "object", "description" => "Parameter name to value."}
          },
          "required" => ["name"]
        },
        callback: &Epix.Tools.stub/1
      ),
      Tool.new!(
        name: "lua_eval",
        description: "Run a Lua snippet; end it with `return <value>`. For logic and arithmetic.",
        parameter_schema: %{
          "type" => "object",
          "properties" => %{"code" => %{"type" => "string", "description" => "Lua source."}},
          "required" => ["code"]
        },
        callback: &Epix.Tools.stub/1
      )
    ]
  end

  @doc "The ready-made tools as prompt lines: `- name(params) — description`."
  @spec render([definition()]) :: String.t()
  def render(definitions) do
    Enum.map_join(definitions, "\n", fn d ->
      "- #{d.name}(#{Enum.join(d.params, ", ")}) — #{d.description}"
    end)
  end
end
