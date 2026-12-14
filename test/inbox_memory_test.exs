defmodule SootGhost.InboxMemoryTest do
  use ExUnit.Case, async: true

  alias SootGhost.{Inbox, Memory}

  describe "Inbox" do
    test "drops the oldest when full and says how many" do
      inbox = Enum.reduce(1..5, Inbox.new(3), &Inbox.push(&2, Inbox.event(:n, "event #{&1}")))

      assert {events, 2, inbox} = Inbox.take(inbox, 10)
      assert Enum.map(events, & &1.text) == ["event 3", "event 4", "event 5"]
      assert {[], 0, _} = Inbox.take(inbox, 10)
    end

    test "coalesces on key, keeps the latest and counts" do
      inbox =
        Inbox.new()
        |> Inbox.push(Inbox.event(:mqtt, "disconnected", key: :mqtt))
        |> Inbox.push(Inbox.event(:door, "opened"))
        |> Inbox.push(Inbox.event(:mqtt, "connected", key: :mqtt))
        |> Inbox.push(Inbox.event(:mqtt, "disconnected again", key: :mqtt))

      assert {[door, mqtt], 0, _} = Inbox.take(inbox, 10)
      assert door.text == "opened"
      assert mqtt.text == "disconnected again"
      assert mqtt.count == 3
    end

    test "take leaves the rest queued" do
      inbox = Enum.reduce(1..4, Inbox.new(), &Inbox.push(&2, Inbox.event(:n, "#{&1}")))
      assert {[_, _], 0, rest} = Inbox.take(inbox, 2)
      assert Inbox.size(rest) == 2
    end
  end

  describe "Memory" do
    test "notes are a bounded ring of clipped one-liners" do
      memory =
        Enum.reduce(
          1..5,
          Memory.new(max_notes: 3, note_chars: 10),
          &Memory.note(&2, "note  number\n#{&1}")
        )

      assert Enum.map(memory.notes, & &1.text) == ["note numb…", "note numb…", "note numb…"]
      assert length(Memory.note(memory, "   ").notes) == 3
    end

    test "forget drops by the number shown in the prompt" do
      memory =
        Memory.new()
        |> Memory.note("a")
        |> Memory.note("b")
        |> Memory.note("c")
        |> Memory.forget(2)

      assert Enum.map(memory.notes, & &1.text) == ["a", "c"]
      assert Memory.forget(memory, 9) == memory
    end

    test "outcomes keep the last few wakes" do
      memory =
        Enum.reduce(1..5, Memory.new(max_outcomes: 2), &Memory.outcome(&2, &1, "did #{&1}"))

      assert memory.outcomes == [%{wake: 4, text: "did 4"}, %{wake: 5, text: "did 5"}]
      assert Memory.outcome(memory, 6, nil) == memory
    end

    test "notes and the wake counter survive dump and load; garbage does not break it" do
      {3, memory} =
        Memory.new() |> Memory.note("keep me") |> Map.put(:wake, 2) |> Memory.begin_wake()

      restored = Memory.load(Memory.new(), Memory.dump(memory))
      assert Enum.map(restored.notes, & &1.text) == ["keep me"]
      assert restored.wake == 3
      assert Memory.load(Memory.new(), "not a term") == Memory.new()
    end
  end
end
