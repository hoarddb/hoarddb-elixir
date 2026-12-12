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

defmodule Hoarddb.Ring.Plan do
  @moduledoc """
  The pure split of one get-many's keys into the frames that carry them, shared
  with every driver through the routing vectors.

  A call under `split_min` keys goes as one frame to the dialled node. From
  there up each key goes to the first member of its copy set the client can
  use, and to the dialled node when there is none. A key sent as local may be
  answered by any usable copy, so the local keys are covered greedily: the
  member that holds a usable copy of the most keys still unplaced takes them,
  and a tie goes to the smallest id, so every driver makes the same plan.
  """

  defmodule Key do
    @moduledoc "One key of a get-many as the plan sees it."

    @enforce_keys [:index, :copies, :local]
    defstruct [:index, :copies, :local]

    @type t :: %__MODULE__{
            index: non_neg_integer(),
            copies: [String.t()],
            local: boolean()
          }
  end

  defmodule Frame do
    @moduledoc """
    The keys one frame carries and the member that should answer it; the member
    `""` is the dialled node, un-routed.
    """

    @enforce_keys [:member, :keys]
    defstruct [:member, :keys]

    @type t :: %__MODULE__{member: String.t(), keys: [non_neg_integer()]}
  end

  defmodule Result do
    @moduledoc "What the plan made of one get-many."

    @enforce_keys [:frames, :unreachable]
    defstruct [:frames, :unreachable]

    @type t :: %__MODULE__{
            frames: [Frame.t()],
            unreachable: [non_neg_integer()]
          }
  end

  @doc """
  Turns the keys of one get-many into the frames that carry them.

  `usable` says whether this client can use a member for the call, and is
  asked about `""` for the dialled node. The dialled node carries its keys
  only while it is usable: otherwise they move to the usable member with the
  smallest id among `members`, and with none usable they are unreachable.
  """
  @spec frames([Key.t()], non_neg_integer(), (String.t() -> boolean()), [String.t()]) ::
          Result.t()
  def frames(keys, split_min, usable, members)
      when is_list(keys) and is_integer(split_min) and is_function(usable, 1) and
             is_list(members) do
    keys_by_member =
      cond do
        keys == [] ->
          %{}

        length(keys) < split_min ->
          %{"" => Enum.map(keys, & &1.index)}

        true ->
          {local, routed} = Enum.split_with(keys, & &1.local)

          routed
          |> Enum.reduce(%{}, fn key, placed ->
            Map.update(placed, key_member(key, usable), [key.index], &(&1 ++ [key.index]))
          end)
          |> place_local(local, usable)
      end

    {keys_by_member, unreachable} = move_dialled(keys_by_member, usable, members)

    frames =
      keys_by_member
      |> Map.keys()
      |> Enum.sort_by(fn member -> {member == "", member} end)
      |> Enum.map(fn member ->
        %Frame{member: member, keys: Enum.sort(keys_by_member[member])}
      end)

    %Result{frames: frames, unreachable: unreachable}
  end

  # The dialled node's frame is only sent while it can answer: otherwise its
  # keys go to the usable member with the smallest id, which forwards them as
  # the dialled node would have, and with no usable member they wait.
  defp move_dialled(keys_by_member, usable, members) do
    case Map.fetch(keys_by_member, "") do
      {:ok, [_ | _] = dialled} ->
        if usable.("") do
          {keys_by_member, []}
        else
          rest = Map.delete(keys_by_member, "")

          case smallest_usable(members, usable) do
            nil -> {rest, Enum.sort(dialled)}
            stand -> {Map.update(rest, stand, dialled, &(&1 ++ dialled)), []}
          end
        end

      _ ->
        {keys_by_member, []}
    end
  end

  defp smallest_usable(members, usable) do
    members
    |> Enum.filter(usable)
    |> Enum.min(fn -> nil end)
  end

  defp key_member(%Key{copies: copies}, usable) do
    Enum.find(copies, "", usable)
  end

  # A local key that no usable copy holds waits for the dialled node; the rest
  # are covered greedily, one member at a time.
  defp place_local(keys_by_member, local, usable) do
    {unplaced, keys_by_member} =
      Enum.reduce(local, {[], keys_by_member}, fn key, {unplaced, placed} ->
        if key_member(key, usable) == "" do
          {unplaced, Map.update(placed, "", [key.index], &(&1 ++ [key.index]))}
        else
          {[key | unplaced], placed}
        end
      end)

    cover(Enum.reverse(unplaced), keys_by_member, usable)
  end

  defp cover([], keys_by_member, _usable), do: keys_by_member

  defp cover(unplaced, keys_by_member, usable) do
    covers =
      Enum.reduce(unplaced, %{}, fn key, counts ->
        key.copies
        |> Enum.filter(usable)
        |> Enum.reduce(counts, fn member, acc -> Map.update(acc, member, 1, &(&1 + 1)) end)
      end)

    most = covers |> Enum.map(fn {_member, count} -> count end) |> Enum.max()

    chosen =
      covers
      |> Enum.filter(fn {_member, count} -> count == most end)
      |> Enum.map(fn {member, _count} -> member end)
      |> Enum.min()

    {placed, rest} =
      Enum.reduce(unplaced, {keys_by_member, []}, fn key, {placed, rest} ->
        if chosen in key.copies do
          {Map.update(placed, chosen, [key.index], &(&1 ++ [key.index])), rest}
        else
          {placed, [key | rest]}
        end
      end)

    cover(Enum.reverse(rest), placed, usable)
  end
end
