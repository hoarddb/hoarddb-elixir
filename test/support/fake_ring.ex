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

defmodule Hoarddb.Test.FakeRing do
  @moduledoc """
  A scripted ring of fake nodes: one TLS listener per member, all behind one
  throwaway ed25519 key, each accepting any number of connections. Every
  connection logs in with the real login exchange, then each frame is handed to
  the test's handler, which answers `{:reply, payload}`, `{:refuse, code,
  message, write_outcome}`, `:close` (end the connection without an answer),
  `:silent`, or `:default` for the ring's own answers: the topology, a bucket
  description and `served:<member>` for a keyed request.

  The ring keeps a log of every frame any member received, which is how a test
  says which member saw which request id how many times.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Reader
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Test.FakeNode
  alias Hoarddb.Trust.Fingerprint
  alias Hoarddb.Wire.Frame
  alias Hoarddb.Wire.Uvarint

  @reply 223
  @error 0xA2
  @topology 222
  @admin 221
  # Every member holds one copy of the account, so they challenge with one salt.
  @account_salt <<7::128>>

  defstruct [:names, :addresses, :fingerprint, :agent]

  @type t :: %__MODULE__{}

  @doc """
  Starts one member per name. Options: `:handler` (`fn member, frame, ring ->
  action`, default `:default`) and `:rf` (database name to replication factor,
  default `%{"app" => 2}`).
  """
  @spec start([String.t()], keyword()) :: t()
  def start(names, options \\ []) when is_list(names) do
    names = Enum.sort(names)
    handler = Keyword.get(options, :handler, fn _member, _frame, _ring -> :default end)
    dir = Path.join(System.tmp_dir!(), "hoarddb-fake-ring-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    key = Path.join(dir, "key.pem")
    cert = Path.join(dir, "cert.pem")

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey ed25519 -nodes -keyout #{key} -out #{cert} -subj /CN=node -days 2),
        stderr_to_stdout: true
      )

    {spki, 0} = System.cmd("openssl", ["pkey", "-in", key, "-pubout", "-outform", "DER"])
    fingerprint = spki |> binary_part(byte_size(spki), -32) |> Fingerprint.of()
    {:ok, _} = Application.ensure_all_started(:ssl)

    {:ok, agent} =
      Agent.start_link(fn ->
        %{
          log: [],
          sockets: %{},
          accepts: %{},
          listeners: %{},
          kv: %{
            epoch: 1,
            state_seq: 1,
            rotation: 0,
            down: [],
            decl_version: 1,
            rf: Keyword.get(options, :rf, %{"app" => 2})
          }
        }
      end)

    listeners =
      for name <- names, into: %{} do
        {:ok, listener} =
          :ssl.listen(0,
            certfile: String.to_charlist(cert),
            keyfile: String.to_charlist(key),
            versions: [:"tlsv1.3"],
            alpn_preferred_protocols: ["hoarddb/1"],
            reuseaddr: true,
            active: false,
            mode: :binary
          )

        {:ok, {_, port}} = :ssl.sockname(listener)
        {name, {listener, "localhost:#{port}"}}
      end

    addresses = Map.new(listeners, fn {name, {_listener, address}} -> {name, address} end)
    ring = %__MODULE__{names: names, addresses: addresses, fingerprint: fingerprint, agent: agent}
    Agent.update(agent, &%{&1 | listeners: Map.new(listeners, fn {n, {l, _}} -> {n, l} end)})

    for {name, {listener, _address}} <- listeners do
      spawn_link(fn -> accept_loop(listener, name, handler, ring) end)
    end

    ring
  end

  @doc "The address the member listens on."
  @spec address(t(), String.t()) :: String.t()
  def address(%__MODULE__{addresses: addresses}, name), do: Map.fetch!(addresses, name)

  @doc "Every frame received so far, oldest first, as `{member, opcode, request_id, payload}`."
  @spec log(t()) :: [{String.t(), non_neg_integer(), binary(), binary()}]
  def log(%__MODULE__{agent: agent}), do: agent |> Agent.get(& &1.log) |> Enum.reverse()

  @doc "The log of the frames with `opcode`."
  @spec log(t(), non_neg_integer()) :: [{String.t(), non_neg_integer(), binary(), binary()}]
  def log(ring, opcode), do: Enum.filter(log(ring), fn {_, op, _, _} -> op == opcode end)

  @doc "How many connections the member has accepted and logged in."
  @spec accepts(t(), String.t()) :: non_neg_integer()
  def accepts(%__MODULE__{agent: agent}, name),
    do: Agent.get(agent, &Map.get(&1.accepts, name, 0))

  @doc "Sets one of the ring's answers: `:epoch`, `:state_seq`, `:rotation`, `:down`, `:decl_version`."
  @spec put(t(), atom(), term()) :: :ok
  def put(%__MODULE__{agent: agent}, key, value) do
    Agent.update(agent, fn state -> %{state | kv: Map.put(state.kv, key, value)} end)
  end

  @doc "Reads one of the ring's answers."
  @spec get(t(), atom()) :: term()
  def get(%__MODULE__{agent: agent}, key), do: Agent.get(agent, & &1.kv[key])

  @doc "Closes every open connection of the member; it keeps accepting new ones."
  @spec drop_connections(t(), String.t()) :: :ok
  def drop_connections(%__MODULE__{agent: agent}, name) do
    sockets =
      Agent.get_and_update(agent, fn s ->
        {Map.get(s.sockets, name, []), %{s | sockets: Map.put(s.sockets, name, [])}}
      end)

    Enum.each(sockets, &:ssl.close/1)
  end

  @doc "Takes the member off the network: its connections close and nothing is accepted."
  @spec kill(t(), String.t()) :: :ok
  def kill(%__MODULE__{agent: agent} = ring, name) do
    listener = Agent.get(agent, &Map.fetch!(&1.listeners, name))
    :ssl.close(listener)
    drop_connections(ring, name)
  end

  @doc "The owner of `slot` under the ring's current rotation: the index into the sorted names."
  @spec owner_index(t(), non_neg_integer()) :: non_neg_integer()
  def owner_index(%__MODULE__{names: names} = ring, slot),
    do: rem(slot + get(ring, :rotation), length(names))

  @doc "The topology reply payload for the ring's current answers."
  @spec topology_payload(t()) :: binary()
  def topology_payload(%__MODULE__{names: names, addresses: addresses} = ring) do
    count = length(names)
    down = get(ring, :down)

    members =
      names
      |> Enum.map(fn name ->
        state = if name in down, do: 3, else: 2
        [<<state, 0>>, text(name), text("internode:" <> name), text(Map.fetch!(addresses, name))]
      end)
      |> then(&[Uvarint.encode(count) | &1])
      |> IO.iodata_to_binary()

    rotation = get(ring, :rotation)

    table =
      for slot <- 0..8191 do
        [
          Uvarint.encode(count)
          | for(place <- 0..(count - 1), do: Uvarint.encode(rem(slot + rotation + place, count)))
        ]
      end
      |> IO.iodata_to_binary()

    databases =
      for {name, rf} <- get(ring, :rf) do
        Value.document(Document.new([{"name", Value.string(name)}, {"rf", Value.int32(rf)}]))
      end

    Document.new([
      {"epoch", Value.int64(get(ring, :epoch))},
      {"state_seq", Value.int64(get(ring, :state_seq))},
      {"members", Value.binary(0, members)},
      {"table", Value.binary(0, table)},
      {"databases", Value.array(databases)}
    ])
    |> Writer.write()
  end

  @doc "A describe_bucket reply payload at the ring's current declaration version."
  @spec describe_payload(t(), String.t()) :: binary()
  def describe_payload(ring, bucket) do
    version = get(ring, :decl_version)

    field = fn id, name, type ->
      Value.document(
        Document.new([
          {"id", Value.int32(id)},
          {"name", Value.string(name)},
          {"type", Value.string(type)}
        ])
      )
    end

    Document.new([
      {"bucket_id", Value.string("00000000000000ab")},
      {"state", Value.string("active")},
      {"decl_version", Value.int64(version)},
      {"schema_version_seen", Value.int64(version)},
      {"bucket", Value.string(bucket)},
      {"fields",
       Value.array([
         field.(1, "Name", "string"),
         field.(2, "Purchases", "fifoStore"),
         field.(3, "Photos", "lifoStore"),
         field.(4, "Friends", "hashStore"),
         field.(5, "Recipes", "btreeStore"),
         field.(6, "Books", "heapStore"),
         field.(7, "Data", "blobStore"),
         field.(8, "Age", "int")
       ])}
    ])
    |> Writer.write()
  end

  defp text(string), do: [Uvarint.encode(byte_size(string)), string]

  defp accept_loop(listener, name, handler, ring) do
    case :ssl.transport_accept(listener) do
      {:ok, transport} ->
        child = spawn_link(fn -> serve(transport, name, handler, ring) end)
        :ssl.controlling_process(transport, child)
        send(child, :go)
        accept_loop(listener, name, handler, ring)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(transport, name, handler, ring) do
    receive do
      :go -> :ok
    end

    # A client that refuses this node's key closes before it logs in: that ends the
    # connection quietly, as a real node's does.
    with {:ok, socket} <- :ssl.handshake(transport, 10_000),
         :ok <-
           FakeNode.login_if_open(socket, "ada", "correct horse battery",
             salt: salt_for(ring, name)
           ) do
      Agent.update(ring.agent, fn s ->
        %{
          s
          | accepts: Map.update(s.accepts, name, 1, &(&1 + 1)),
            sockets: Map.update(s.sockets, name, [socket], &[socket | &1])
        }
      end)

      loop(socket, name, handler, ring)
    else
      :challenged_only -> Agent.update(ring.agent, &bump(&1, {:challenged_only, name}))
      _ended -> :ok
    end
  end

  defp bump(state, key), do: %{state | kv: Map.update(state.kv, key, 1, &(&1 + 1))}

  # `put(ring, {:salt, member}, salt)` makes a member challenge with that salt: a
  # node that has not applied the account's latest change, or one that has.
  defp salt_for(ring, name) do
    get(ring, {:salt, name}) || @account_salt
  end

  defp loop(socket, name, handler, ring) do
    case FakeNode.read_frame(socket, :infinity) do
      {:ok, %Frame{} = frame} ->
        Agent.update(ring.agent, fn s ->
          %{s | log: [{name, frame.opcode, frame.request_id, frame.payload} | s.log]}
        end)

        action =
          case handler.(name, frame, ring) do
            :default -> default(name, frame, ring)
            other -> other
          end

        if act(socket, frame, action), do: loop(socket, name, handler, ring)

      {:error, _closed} ->
        :ok
    end
  end

  defp act(socket, frame, {:reply, payload}) do
    FakeNode.send_frame(socket, @reply, frame.request_id, payload) == :ok
  end

  defp act(socket, frame, {:refuse, code, message, write_outcome}) do
    members = [{"code", Value.int32(code)}, {"message", Value.string(message)}]

    members =
      if write_outcome,
        do: members ++ [{"write_outcome", Value.string(write_outcome)}],
        else: members

    FakeNode.send_frame(
      socket,
      @error,
      frame.request_id,
      members |> Document.new() |> Writer.write()
    ) == :ok
  end

  defp act(_socket, _frame, :silent), do: true

  defp act(socket, _frame, :close) do
    :ssl.close(socket)
    false
  end

  defp default(_name, %Frame{opcode: @topology}, ring), do: {:reply, topology_payload(ring)}

  defp default(_name, %Frame{opcode: @admin, payload: payload}, ring) do
    {:ok, %Value{payload: bucket}} = payload |> Reader.read() |> Document.fetch("bucket")
    {:reply, describe_payload(ring, bucket)}
  end

  defp default(name, _frame, _ring), do: {:reply, "served:" <> name}
end
