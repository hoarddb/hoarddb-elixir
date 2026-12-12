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

defmodule Hoarddb.Client.Topology do
  @moduledoc """
  The cluster view a ring node answers a topology request with: the ranked
  members and where each is dialled, the ranking of every slot, and the
  replication factor of each database the session may see. The view is
  immutable; the client asks again when it needs a newer one.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Ring.Member
  alias Hoarddb.Ring.Slot
  alias Hoarddb.Ring.SlotTable
  alias Hoarddb.Wire.Uvarint

  @state_active 2
  @state_down 3
  @state_leaving 4
  @min_member_bytes 6

  @enforce_keys [:epoch, :state_seq, :members, :addresses, :table, :replication]
  defstruct [:epoch, :state_seq, :members, :addresses, :table, :replication]

  @type t :: %__MODULE__{
          epoch: non_neg_integer(),
          state_seq: non_neg_integer(),
          members: [Member.t()],
          addresses: %{String.t() => String.t()},
          table: SlotTable.t(),
          replication: %{String.t() => pos_integer()}
        }

  @doc "The request that asks for the whole view: epoch and state sequence both zero."
  @spec whole_view_request() :: binary()
  def whole_view_request do
    Writer.write(Document.new([{"epoch", Value.int64(0)}, {"state_seq", Value.int64(0)}]))
  end

  @doc """
  The copy set of `slot` in `database`, best first with down members included;
  empty when the database is not in the view.
  """
  @spec copies(t(), String.t(), non_neg_integer()) :: [Member.t()]
  def copies(%__MODULE__{table: table, replication: replication}, database, slot) do
    case Map.fetch(replication, database) do
      {:ok, factor} -> SlotTable.copies(table, slot, factor)
      :error -> []
    end
  end

  @doc """
  Reads the payload of a topology reply that carries a view. The error names
  the part that cannot be read.
  """
  @spec decode(binary()) :: {:ok, t()} | {:error, String.t()}
  def decode(payload) when is_binary(payload) do
    document = Reader.read(payload)

    if match?({:ok, %Value{payload: true}}, Document.fetch(document, "unchanged")) do
      throw({:bad, "the node answered a request for the whole topology with 'unchanged'"})
    end

    epoch = number(document, "epoch")
    state_seq = number(document, "state_seq")
    {members, addresses} = document |> blob("members") |> read_members()
    ranks = document |> blob("table") |> read_table(length(members))

    {:ok,
     %__MODULE__{
       epoch: epoch,
       state_seq: state_seq,
       members: members,
       addresses: addresses,
       table: SlotTable.new(members, ranks),
       replication: replication(document)
     }}
  rescue
    error in [Hoarddb.Bson.ProtocolError, Hoarddb.Wire.Uvarint.Refusal, ArgumentError] ->
      {:error, Exception.message(error)}
  catch
    {:bad, message} -> {:error, message}
  end

  defp number(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: type, payload: number}} when type in [:int32, :int64] -> number
      _ -> throw({:bad, "#{name} is missing or is not a whole number"})
    end
  end

  defp blob(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: :binary, payload: {_sub_type, bytes}}} -> bytes
      _ -> throw({:bad, "#{name} is missing or is not binary"})
    end
  end

  defp replication(document) do
    case Document.fetch(document, "databases") do
      {:ok, %Value{type: :array, payload: rows}} ->
        Map.new(rows, fn
          %Value{type: :document, payload: row} ->
            {text_member(row, "name"), number(row, "rf")}

          _other ->
            throw({:bad, "a databases row is not a document"})
        end)

      _ ->
        %{}
    end
  end

  defp text_member(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: :string, payload: text}} -> text
      _ -> throw({:bad, "#{name} is missing or is not a string"})
    end
  end

  defp read_members(blob) do
    {count, used} = Uvarint.read(blob)
    rest = binary_part(blob, used, byte_size(blob) - used)

    if count > 65_535 or count > div(byte_size(rest), @min_member_bytes) do
      throw({:bad, "#{count} members are claimed and #{byte_size(rest)} bytes follow"})
    end

    {members, addresses, tail} =
      Enum.reduce(0..(count - 1)//1, {[], %{}, rest}, fn index, {members, addresses, bytes} ->
        {member, address, bytes} = read_member(bytes, index, members)
        {[member | members], Map.put(addresses, member.id, address), bytes}
      end)

    if tail != "", do: throw({:bad, "#{byte_size(tail)} bytes follow the last member"})
    {Enum.reverse(members), addresses}
  end

  defp read_member(<<state_byte, _flags, rest::binary>>, index, members) do
    state =
      case state_byte do
        @state_active ->
          :active

        @state_down ->
          :down

        @state_leaving ->
          :leaving

        other ->
          throw(
            {:bad,
             "member #{index} has state byte #{other}; a members list holds only 2, 3 and 4"}
          )
      end

    {id, rest} = read_text(rest)
    {_data_address, rest} = read_text(rest)
    {client_address, rest} = read_text(rest)

    if id == "" or (members != [] and hd(members).id >= id) do
      throw(
        {:bad,
         "member #{index} has id #{inspect(id)}; members are listed once each, sorted by id"}
      )
    end

    {%Member{id: id, state: state}, client_address, rest}
  end

  defp read_member(_bytes, index, _members), do: throw({:bad, "member #{index} is cut short"})

  defp read_text(bytes) do
    {length, used} = Uvarint.read(bytes)
    rest = binary_part(bytes, used, byte_size(bytes) - used)
    if length > byte_size(rest), do: throw({:bad, "a text is longer than the bytes that follow"})
    <<text::binary-size(length), tail::binary>> = rest
    {text, tail}
  end

  defp read_table(blob, member_count) do
    {ranks, tail} =
      Enum.reduce(0..(Slot.count() - 1), {[], blob}, fn slot, {ranks, bytes} ->
        {listing, used} = Uvarint.read(bytes)

        if listing != member_count do
          throw(
            {:bad,
             "slot #{slot} lists #{listing} names and the reply ranks #{member_count} members"}
          )
        end

        {row, bytes} =
          read_row(binary_part(bytes, used, byte_size(bytes) - used), member_count, slot)

        {[row | ranks], bytes}
      end)

    if tail != "", do: throw({:bad, "#{byte_size(tail)} bytes follow the last slot of the table"})
    ranks |> Enum.reverse() |> Enum.concat()
  end

  defp read_row(bytes, member_count, slot) do
    {row, bytes} =
      Enum.reduce(1..member_count//1, {[], bytes}, fn _place, {row, bytes} ->
        {index, used} = Uvarint.read(bytes)

        if index >= member_count or index in row do
          throw(
            {:bad,
             "slot #{slot} names rank index #{index}, which is not below #{member_count} or is named twice"}
          )
        end

        {[index | row], binary_part(bytes, used, byte_size(bytes) - used)}
      end)

    {Enum.reverse(row), bytes}
  end
end
