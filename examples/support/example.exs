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

# Shared by every example: reads the connection settings from the environment, opens
# the client and gives the examples a few small helpers. Not an example itself.
defmodule HoarddbExample do
  @moduledoc false

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value

  @required [
    {"HOARDDB_ADDRESS", "the host:port of any ring member, for example 127.0.0.1:7433"},
    {"HOARDDB_USER", "the account to log in as, for example admin"},
    {"HOARDDB_PASSWORD", "that account's password"},
    {"HOARDDB_FINGERPRINT",
     "the server's key, SHA256: and 64 hex characters, printed in its log at start"}
  ]

  @doc "Stops with a message naming every missing variable; otherwise returns the settings."
  def settings do
    missing = for {name, hint} <- @required, System.get_env(name) in [nil, ""], do: {name, hint}

    if missing != [] do
      for {name, hint} <- missing, do: IO.puts(:stderr, "#{name} is not set: it is #{hint}.")

      IO.puts(
        :stderr,
        "Set the variables above (see README.md, Quickstart) and run the example again."
      )

      System.halt(2)
    end

    %{
      address: System.fetch_env!("HOARDDB_ADDRESS"),
      user: System.fetch_env!("HOARDDB_USER"),
      password: System.fetch_env!("HOARDDB_PASSWORD"),
      fingerprint: System.fetch_env!("HOARDDB_FINGERPRINT"),
      database: System.get_env("HOARDDB_DATABASE") || "app"
    }
  end

  @doc "Connects with the pinned key; stops with the driver's own message when it cannot."
  def connect(overrides \\ []) do
    s = settings()

    # A ring has one key per member; HOARDDB_FINGERPRINT may list them, comma separated.
    keys = s.fingerprint |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    options =
      Keyword.merge(
        [seeds: [s.address], user: s.user, password: s.password, fingerprints: keys],
        overrides
      )

    options =
      if overrides[:fingerprint], do: Keyword.delete(options, :fingerprints), else: options

    {:ok, client} = Hoarddb.connect(options)
    client
  end

  @doc "The bucket User of the database the examples use (HOARDDB_DATABASE, default app)."
  def users(client), do: Hoarddb.bucket(client, settings().database, "User")

  @doc "A document id no other run shares."
  def unique(stem), do: stem <> "-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  @doc "Unwraps {:ok, value}; on an error prints the driver's message and stops."
  def ok!({:ok, value}, _step), do: value

  def ok!({:error, error}, step) do
    IO.puts(:stderr, "#{step} failed (#{inspect(error.kind)}): #{Exception.message(error)}")
    System.halt(1)
  end

  @doc "The plain Elixir value of one field of a document, or nil."
  def field(nil, _name), do: nil

  def field(%Document{} = document, name) do
    case Document.fetch(document, name) do
      {:ok, %Value{payload: payload}} -> payload
      :error -> nil
    end
  end

  def string(text), do: Value.string(text)
  def int(number), do: Value.int32(number)

  @doc "An element with one text field, the shape the store examples push."
  def item(text), do: [Text: Value.string(text)]

  @doc "The Text field of each element, in order."
  def texts(elements), do: Enum.map(elements, &field(&1, "Text"))

  @doc "Prints one line of the example's output."
  def say(line), do: IO.puts(line)
end
