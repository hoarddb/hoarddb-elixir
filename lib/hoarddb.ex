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

defmodule Hoarddb do
  @moduledoc """
  A client for the hoardDB ring wire protocol.

  Ring mode only: a connection names one node, and the node routes each request to
  the bucket's owner. `connect/1` returns the client, `bucket/3` a handle on one
  bucket, and `Hoarddb.Bucket` and `Hoarddb.Store` hold the verbs.

  ```elixir
  alias Hoarddb.Bson.Value

  {:ok, client} =
    Hoarddb.connect(
      seeds: ["localhost:7433"],
      user: "ada",
      password: "secret",
      fingerprint: "SHA256:..."
    )

  users = Hoarddb.bucket(client, "app", "User")
  {:ok, _} = Hoarddb.Bucket.insert(users, "ada", Name: Value.string("Ada"))
  {:ok, ada} = Hoarddb.Bucket.get(users, "ada")
  ```
  """

  @doc """
  Starts a client and returns it. Nothing is dialled until the first request; a
  missing or mixed option fails here, naming the option and the fix. The options
  are those of `Hoarddb.Client.start_link/1`.

  ```elixir
  {:ok, client} =
    Hoarddb.connect(seeds: ["localhost:7433"], user: "ada", password: "secret", insecure: true)
  ```
  """
  @spec connect(keyword()) :: {:ok, pid()} | {:error, Hoarddb.Client.Error.t()}
  def connect(options) when is_list(options), do: Hoarddb.Client.start_link(options)

  @doc """
  A handle on the bucket `name` of `database`. It holds no connection and does no
  I/O.

  ```elixir
  users = Hoarddb.bucket(client, "app", "User")
  ```
  """
  @spec bucket(GenServer.server(), String.t(), String.t()) :: Hoarddb.Bucket.t()
  def bucket(client, database, name) when is_binary(database) and is_binary(name),
    do: %Hoarddb.Bucket{client: client, database: database, name: name}

  @doc """
  Ends every connection of the client.

  ```elixir
  :ok = Hoarddb.close(client)
  ```
  """
  @spec close(GenServer.server()) :: :ok
  def close(client), do: Hoarddb.Client.close(client)
end
