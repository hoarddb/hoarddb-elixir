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

defmodule Hoarddb.Client.BucketHeader do
  @moduledoc """
  The declaration of one bucket as `describe_bucket` answers it. A request is
  built from the cached header; the client reads it again when the server says
  the declaration moved.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value

  @enforce_keys [
    :database,
    :bucket,
    :bucket_id,
    :state,
    :decl_version,
    :schema_version_seen,
    :fields
  ]
  defstruct [:database, :bucket, :bucket_id, :state, :decl_version, :schema_version_seen, :fields]

  @type field :: %{id: integer(), name: String.t(), type: String.t()}
  @type t :: %__MODULE__{
          database: String.t(),
          bucket: String.t(),
          bucket_id: non_neg_integer(),
          state: String.t(),
          decl_version: integer(),
          schema_version_seen: integer(),
          fields: [field()]
        }

  @doc """
  Reads a describe_bucket reply document; `{:error, message}` names the member
  that is missing or of the wrong type.
  """
  @spec from_document(String.t(), String.t(), Document.t()) :: {:ok, t()} | {:error, String.t()}
  def from_document(database, bucket, %Document{} = document) do
    with {:ok, hex} <- text(document, "bucket_id"),
         {:ok, bucket_id} <- parse_id(hex),
         {:ok, state} <- text(document, "state"),
         {:ok, decl_version} <- number(document, "decl_version"),
         {:ok, seen} <- number(document, "schema_version_seen"),
         {:ok, fields} <- fields(document) do
      {:ok,
       %__MODULE__{
         database: database,
         bucket: bucket,
         bucket_id: bucket_id,
         state: state,
         decl_version: decl_version,
         schema_version_seen: seen,
         fields: fields
       }}
    end
  end

  defp parse_id(hex) do
    case Integer.parse(hex, 16) do
      {id, ""} -> {:ok, id}
      _ -> {:error, "bucket_id #{inspect(hex)} is not hexadecimal"}
    end
  end

  defp text(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: :string, payload: text}} -> {:ok, text}
      _ -> {:error, "#{name} is missing or is not a string"}
    end
  end

  defp number(document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{type: type, payload: number}} when type in [:int32, :int64] -> {:ok, number}
      _ -> {:error, "#{name} is missing or is not a whole number"}
    end
  end

  defp fields(document) do
    case Document.fetch(document, "fields") do
      {:ok, %Value{type: :array, payload: items}} ->
        items |> Enum.reduce_while({:ok, []}, &field/2) |> reversed()

      _ ->
        {:error, "fields is missing or is not an array"}
    end
  end

  defp field(%Value{type: :document, payload: entry}, {:ok, acc}) do
    with {:ok, name} <- text(entry, "name"),
         {:ok, type} <- text(entry, "type"),
         {:ok, id} <- number(entry, "id") do
      {:cont, {:ok, [%{id: id, name: name, type: type} | acc]}}
    else
      {:error, message} -> {:halt, {:error, "a field: " <> message}}
    end
  end

  defp field(_other, _acc), do: {:halt, {:error, "a field is not a document"}}

  defp reversed({:ok, fields}), do: {:ok, Enum.reverse(fields)}
  defp reversed(error), do: error
end
