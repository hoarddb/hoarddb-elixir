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

defmodule Hoarddb.Bson.Document do
  @moduledoc """
  A BSON document: an ordered list of field name and `Hoarddb.Bson.Value` pairs.

  The order is the wire order, and it is part of the document: two documents with the
  same fields in a different order are different bytes, so the entries are a list and
  never a map. `put/3` keeps the position the first insertion gave a field, which is
  what a map means and also the order the bytes carry.
  """

  alias Hoarddb.Bson.Value

  @enforce_keys [:entries]
  defstruct entries: []

  @type t :: %__MODULE__{entries: [{String.t(), Value.t()}]}

  @doc "A document of the pairs, in the order given."
  @spec new([{String.t(), Value.t()}]) :: t()
  def new(pairs \\ []) when is_list(pairs) do
    unless Enum.all?(pairs, &pair?/1) do
      raise ArgumentError,
            "A BSON document pairs a field name with a value, and these do not: " <>
              "#{inspect(Enum.reject(pairs, &pair?/1))}. Fix: pass [{\"name\", Value.string(\"Ada\")}]."
    end

    %__MODULE__{entries: pairs}
  end

  @doc """
  The document with the field `key` holding the value: a new field is appended, and
  an existing one keeps the position of its first insertion.
  """
  @spec put(t(), String.t(), Value.t()) :: t()
  def put(%__MODULE__{entries: entries} = document, key, %Value{} = value) when is_binary(key) do
    %{document | entries: put_entry(entries, key, value)}
  end

  def put(%__MODULE__{}, key, other) do
    raise ArgumentError,
          "A document field needs a binary name and a Hoarddb.Bson.Value, found " <>
            "#{inspect(key)} and #{inspect(other)}. Fix: build the value with a " <>
            "Hoarddb.Bson.Value function, such as document |> Document.put(\"age\", Value.int32(36))."
  end

  @doc "The value of the field `key`, or `:error` when the document has no such field."
  @spec fetch(t(), String.t()) :: {:ok, Value.t()} | :error
  def fetch(%__MODULE__{entries: entries}, key) when is_binary(key) do
    case List.keyfind(entries, key, 0) do
      {_key, value} -> {:ok, value}
      nil -> :error
    end
  end

  def fetch(%__MODULE__{}, key) do
    raise ArgumentError,
          "A document field name is text, and this one is #{inspect(key)}. Fix: fetch the " <>
            "field by its name as a binary, such as Document.fetch(document, \"name\")."
  end

  @doc "The fields in wire order."
  @spec to_list(t()) :: [{String.t(), Value.t()}]
  def to_list(%__MODULE__{entries: entries}), do: entries

  @doc "How many fields the document has."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{entries: entries}), do: length(entries)

  defp pair?({key, %Value{}}) when is_binary(key), do: true
  defp pair?(_other), do: false

  defp put_entry(entries, key, value) do
    if Enum.any?(entries, fn {existing, _value} -> existing == key end) do
      Enum.map(entries, fn
        {^key, _old_value} -> {key, value}
        entry -> entry
      end)
    else
      entries ++ [{key, value}]
    end
  end
end
