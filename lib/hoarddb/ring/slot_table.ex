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

defmodule Hoarddb.Ring.Member do
  @moduledoc "One ring member: the id a reply lists and the state it gives."

  @enforce_keys [:id, :state]
  defstruct [:id, :state]

  @type state :: :active | :down | :leaving
  @type t :: %__MODULE__{id: String.t(), state: state()}
end

defmodule Hoarddb.Ring.SlotTable do
  @moduledoc """
  The ranking of every slot of the ring, as a topology reply carries it: for
  each of the 8192 slots the members ranked best first, down members included
  so a caller can read the copy set and the owner.

  It costs what the reply's own table costs: the members once and one rank
  index per member per slot.
  """

  @enforce_keys [:members, :ranks]
  defstruct [:members, :ranks]

  alias Hoarddb.Ring.Member
  alias Hoarddb.Ring.Slot

  @type t :: %__MODULE__{members: [Member.t()], ranks: tuple()}

  @doc """
  A table of `members` and one rank index per member for each of the 8192
  slots, best first.
  """
  @spec new([Member.t()], [non_neg_integer()]) :: t()
  def new(members, ranks) when is_list(members) and is_list(ranks) do
    wanted = Slot.count() * length(members)

    if length(ranks) != wanted do
      raise ArgumentError,
            "A table of #{length(members)} members takes #{wanted} rank indexes " <>
              "(#{Slot.count()} slots), and #{length(ranks)} were given. Fix: give every " <>
              "slot one rank index per member."
    end

    %__MODULE__{members: members, ranks: List.to_tuple(ranks)}
  end

  @doc "The ranking of `slot`, best first, down members included."
  @spec ranking(t(), non_neg_integer()) :: [Member.t()]
  def ranking(%__MODULE__{members: []}, _slot), do: []

  def ranking(%__MODULE__{} = table, slot) do
    if slot < 0 or slot >= Slot.count(), do: [], else: row(table, slot)
  end

  defp row(%__MODULE__{members: members, ranks: ranks}, slot) do
    count = length(members)

    for place <- 0..(count - 1) do
      Enum.at(members, elem(ranks, slot * count + place))
    end
  end

  @doc """
  The copy set of `slot`: the first `replicas` members of its ranking, down
  members included, or all of them when the ranking is shorter. Empty for a
  factor under 1 and for a slot out of range.
  """
  @spec copies(t(), non_neg_integer(), integer()) :: [Member.t()]
  def copies(%__MODULE__{}, _slot, replicas) when replicas < 1, do: []

  def copies(table, slot, replicas) do
    table |> ranking(slot) |> Enum.take(replicas)
  end

  @doc """
  The first member of the copy set that is not down, or `nil`. A ranked
  member outside the copy set holds no copy, so it is never the owner even
  when every copy is down.
  """
  @spec owner(t(), non_neg_integer(), integer()) :: Member.t() | nil
  def owner(table, slot, replicas) do
    table
    |> copies(slot, replicas)
    |> Enum.find(fn %Member{state: state} -> state != :down end)
  end
end
