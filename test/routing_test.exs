# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Boeger IT Sh.p.k
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule Hoarddb.Conformance.RoutingTest do
  @moduledoc """
  The xxHash64, the ring slot and the placement plans of
  `driver-vectors/ring-routing.json`.

  Tagged `:routing`, which is the step's check (`mix test --only routing`).
  Every row of the file is registered as run by one of these tests, so a
  placement or a plan added to the corpus fails the run-or-held check here
  instead of passing unnoticed.
  """

  use ExUnit.Case, async: true

  @moduletag :routing

  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Hex
  alias Hoarddb.Conformance.Testdata
  alias Hoarddb.Ring.Member
  alias Hoarddb.Ring.Plan
  alias Hoarddb.Ring.Slot
  alias Hoarddb.Ring.SlotTable
  alias Hoarddb.Ring.XxHash

  @routing_file "driver-vectors/ring-routing.json"

  test "XxHashMatchesItsPublishedReferenceValues" do
    cases = [
      {"the empty input", <<>>, 0xEF46DB3751D8E999},
      {"the letter a", "a", 0xD24EC4F1A98C6E5B},
      {"1 counting byte", counting_bytes(1), 0xE934A84ADB052768},
      {"3 counting bytes", counting_bytes(3), 0xE5C7BB4533BC65DD},
      {"4 counting bytes", counting_bytes(4), 0xFFCED8604453CC1E},
      {"8 counting bytes", counting_bytes(8), 0x884A173614B81B8D},
      {"31 counting bytes", counting_bytes(31), 0xC346D2B59B4D8EE1},
      {"32 counting bytes", counting_bytes(32), 0xCBF59C5116FF32B4},
      {"33 counting bytes", counting_bytes(33), 0x0C535D1ACAFB8EAD},
      {"64 counting bytes", counting_bytes(64), 0xF7C67301DB6713F0},
      {"100 counting bytes", counting_bytes(100), 0x6AC1E58032166597}
    ]

    for {name, input, want} <- cases do
      got = XxHash.hash64(input)

      assert got == want,
             "xxHash64 of #{name} is #{hex64(got)}, want #{hex64(want)}."
    end
  end

  test "PlacementKeyKeepsTheLengthsApart" do
    encoded_id = <<0x50, "p1", 0x00, 0x00>>

    assert Hex.from_bytes(Slot.placement_key("app", "Person", encoded_id)) ==
             "0361707006506572736f6e5070310000",
           "the placement key of app.Person p1 is not the length-prefixed key the server hashes."

    assert Slot.of("app", "Person", encoded_id) == 4962,
           "the slot of app.Person p1 is not the server's 4962."

    assert Slot.of("a", "bc", <<0x10>>) == 16,
           "a missing bucket length prefix moved the slot of a.bc away from 16."

    assert Slot.of("ab", "c", <<0x10>>) == 7264,
           "a missing database length prefix moved the slot of ab.c away from 7264."
  end

  test "EveryPlacementLandsInTheServersSlot" do
    placements = routing()["placements"]

    assert length(placements) == 64,
           "the routing file has #{length(placements)} placements, not the 64 the step pins."

    for {placement, row} <- Enum.with_index(placements) do
      encoded_id = Hex.to_bytes(placement["encoded_id_hex"])
      slot = Slot.of(placement["database"], placement["bucket"], encoded_id)

      assert slot == placement["slot"],
             "placement #{row} (#{placement["database"]}.#{placement["bucket"]} " <>
               "#{placement["id"]}): slot #{slot}, want #{placement["slot"]}."
    end
  end

  test "CopiesAndOwnerFollowFromATableThatRanksTheRowsCopiesFirst" do
    members = members()
    member_ids = Enum.map(members, & &1.id)
    replication_factors = replication_factors()
    placements = routing()["placements"]

    for {placement, row} <- Enum.with_index(placements) do
      slot = placement["slot"]
      copies = placement["copies"]
      owner = placement["owner"]

      copy_indexes = Enum.map(copies, fn id -> Enum.find_index(member_ids, &(&1 == id)) end)

      assert Enum.all?(copy_indexes, &is_integer/1),
             "placement #{row} copies #{inspect(copies)}, which are not all members " <>
               "#{inspect(member_ids)}."

      ranking =
        copy_indexes ++
          for {id, index} <- Enum.with_index(member_ids), id not in copies, do: index

      ranks =
        for ranked_slot <- 0..(Slot.count() - 1),
            place <- 0..(length(members) - 1) do
          if ranked_slot == slot, do: Enum.at(ranking, place), else: place
        end

      table = SlotTable.new(members, ranks)
      replicas = replication_factors[placement["database"]]

      got_copies = table |> SlotTable.copies(slot, replicas) |> Enum.map(& &1.id)

      assert got_copies == copies,
             "placement #{row}: copies #{inspect(got_copies)}, want #{inspect(copies)}."

      got_owner =
        case SlotTable.owner(table, slot, replicas) do
          nil -> ""
          %Member{id: id} -> id
        end

      assert got_owner == owner,
             "placement #{row}: owner #{inspect(got_owner)}, want #{inspect(owner)}."
    end
  end

  test "EveryPlanRowMakesTheServersFrames" do
    placements = routing()["placements"]
    member_ids = Enum.map(members(), & &1.id)
    down = MapSet.new(for member <- members(), member.state == :down, do: member.id)
    plans = routing()["plans"]

    assert length(plans) == 14,
           "the routing file has #{length(plans)} plans, not the 14 the step pins."

    for plan <- plans do
      keys =
        plan["keys"]
        |> Enum.with_index()
        |> Enum.map(fn {key, index} ->
          placement = Enum.at(placements, key["placement"])

          %Plan.Key{
            index: index,
            copies: Enum.reject(placement["copies"], &MapSet.member?(down, &1)),
            local: key["local"]
          }
        end)

      usable_members = MapSet.new(plan["usable"])
      dialled_usable = plan["dialled_usable"]

      usable = fn
        "" -> dialled_usable
        member -> MapSet.member?(usable_members, member)
      end

      made = Plan.frames(keys, plan["split_min"], usable, member_ids)
      got = Enum.map(made.frames, fn frame -> {frame.member, frame.keys} end)
      want = Enum.map(plan["frames"], fn frame -> {frame["member"], frame["keys"]} end)

      assert got == want,
             "#{plan["name"]}: frames #{inspect(got)}, want #{inspect(want)}."

      assert made.unreachable == plan["unreachable"],
             "#{plan["name"]}: unreachable #{inspect(made.unreachable)}, " <>
               "want #{inspect(plan["unreachable"])}."
    end
  end

  test "EveryRoutingRowIsRegistered" do
    placements = routing()["placements"]
    plans = routing()["plans"]

    registry =
      Enum.reduce(placements, Held.new(), fn placement, held ->
        Held.run(held, placement_row(placement), "EveryPlacementLandsInTheServersSlot")
      end)

    registry =
      Enum.reduce(plans, registry, fn plan, held ->
        Held.run(held, plan_row(plan), "EveryPlanRowMakesTheServersFrames")
      end)

    keys = Enum.map(placements, &placement_row/1) ++ Enum.map(plans, &plan_row/1)
    unknown = "#{@routing_file}:a row nobody decided about"

    assert Held.uncovered(registry, keys) == [],
           "these routing rows are neither run by a test nor held by a rule: " <>
             inspect(Held.uncovered(registry, keys))

    assert Held.uncovered(registry, keys ++ [unknown]) == [unknown],
           "the run-or-held check did not report exactly the undecided row."
  end

  defp routing, do: Testdata.load(@routing_file)

  defp members do
    for member <- routing()["members"] do
      %Member{id: member["id"], state: member_state(member["state"])}
    end
  end

  defp member_state("active"), do: :active
  defp member_state("down"), do: :down
  defp member_state("leaving"), do: :leaving

  defp replication_factors do
    Map.new(routing()["databases"], fn database -> {database["name"], database["rf"]} end)
  end

  defp placement_row(placement) do
    "placement/#{placement["database"]}/#{placement["bucket"]}/#{placement["id"]}"
  end

  defp plan_row(plan), do: "plan/#{plan["name"]}"

  defp counting_bytes(count) do
    for index <- 0..(count - 1), into: <<>>, do: <<index>>
  end

  defp hex64(number) do
    number
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(16, "0")
  end
end
