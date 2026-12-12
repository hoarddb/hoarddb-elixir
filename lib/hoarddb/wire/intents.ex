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

defmodule Hoarddb.Wire.Intents do
  @moduledoc """
  The refusals the wire makes of a request a typed caller can build.

  Each check states one rule of `ring-inputs.json`'s `intents`, in the text the
  node's own refusal uses, so a caller learns the rule before the request is
  framed and never spends a round trip on it. Every encoder runs its check first:
  a request holding one of these forms writes no byte.

  A refusal here is the node's sentence, not the driver's. Where this driver's
  own encoder would also refuse the request, its words are a paraphrase; the
  intents corpus holds the sentence the caller is owed, so the check comes before
  the encoder looks at the member.
  """

  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Refusal, as: CanonicalRefusal
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Keyed.Refusal

  @limits Constants.limits()
  @value_rules Constants.value_rules()
  @max_peek Map.fetch!(@limits, "MaxPeek")
  @max_batch_ops Map.fetch!(@limits, "MaxBatchOps")
  @max_node_text Map.fetch!(@limits, "MaxNodeText")
  @slot_min Map.fetch!(@value_rules, "slot_min")
  @slot_max Map.fetch!(@value_rules, "slot_max")
  @port_min Map.fetch!(@value_rules, "port_min")
  @port_max Map.fetch!(@value_rules, "port_max")

  @documents Constants.documents() |> Map.new(&{&1["name"], &1})
  @read_classes Constants.read_classes() |> Map.values() |> MapSet.new()

  @empty_fields "fields is empty. Send at least one field name such as [\"Name\"], or " <>
                  "leave fields out to get every field"

  # The order the node's unknown-command refusal lists the commands in.
  # ring-constants.json carries the same words in another order (sync_database is
  # eleventh there); the refusal is a sentence a caller reads, so the sentence's
  # order is what this table holds.
  @admin_commands [
    "create_database",
    "create_bucket",
    "alter_bucket",
    "drop_bucket",
    "describe_bucket",
    "show_buckets",
    "show_databases",
    "describe_database",
    "describe_node",
    "alter_database",
    "seeding_status",
    "seeding_retry",
    "seeding_forget",
    "upgrade_status",
    "finalize",
    "join",
    "promote",
    "leave",
    "remove_node",
    "replace_node",
    "create_user",
    "alter_user",
    "drop_user",
    "grant_role",
    "revoke_role",
    "show_users",
    "describe_user",
    "sync_database"
  ]

  @doc """
  Refuses a list this wire would refuse; returns `:ok` when it is one the node
  takes.

  A `fields` list that is present and empty names nothing to return, and a name
  written twice is a request the node refuses rather than a set it dedupes.
  """
  @spec check_list(Hoarddb.Wire.Canonical.List.t()) :: :ok
  def check_list(%{fields: nil}), do: :ok

  def check_list(%{fields: []}) do
    raise CanonicalRefusal, message: @empty_fields
  end

  def check_list(%{fields: fields}) when is_list(fields) do
    Enum.reduce(fields, MapSet.new(), fn name, seen ->
      if MapSet.member?(seen, name) do
        raise CanonicalRefusal,
          message: "fields names #{inspect(name)} twice. Send each field name once"
      end

      MapSet.put(seen, name)
    end)

    :ok
  end

  def check_list(_request), do: :ok

  @doc """
  Refuses an admin command this wire would refuse; returns `:ok` when it is one
  the node takes.

  The command must be one of the wire's own, `alter_bucket` must say whether it
  adds or drops or changes an expiry, a seeding action must carry the slot (and,
  for a status, the database the slot belongs to), `join` must carry a
  `host:port`, only `join` takes a witness, and every command carries exactly the
  members its document table declares.
  """
  @spec check_admin(Hoarddb.Wire.Canonical.Admin.t()) :: :ok
  def check_admin(%{cmd: cmd} = request) do
    if not admin_command?(cmd) do
      raise CanonicalRefusal, message: unknown_command(cmd)
    end

    check_alter(request)
    check_seeding_status(request)
    check_seeding_slot(request)
    check_join(request)
    check_witness(cmd, request)
    check_members(request)
  end

  @doc """
  Refuses a keyed read this wire would refuse; returns `:ok` when it is one the
  node takes.

  The class byte must be a write or a read class, a peek's count must be 1 to
  #{@max_peek}, and a `get_fields` must name at least one field.
  """
  @spec check_read(Hoarddb.Wire.KeyedRead.Read.t()) :: :ok
  def check_read(%{class: class} = read) when is_integer(class) do
    cond do
      not write_class?(class) and not MapSet.member?(@read_classes, class) ->
        raise Refusal,
          message:
            "request class 0x#{hex(class)} is neither a write (0x01 to 0x09) nor a read " <>
              "(0x81 to 0x84, 0x87 to 0x8B). Nothing was done; send a class from one of " <>
              "those ranges"

      class == 130 and not peek_count?(read.limit) ->
        raise Refusal,
          message:
            "read class 0x#{hex(class)} asks for count #{inspect(read.limit)} and it must be " <>
              "1 to #{@max_peek}"

      class == 137 and read.fields in [nil, []] ->
        raise Refusal, message: @empty_fields

      true ->
        :ok
    end
  end

  def check_read(_read), do: :ok

  @doc """
  Refuses a batch this wire would refuse; returns `:ok` when it is one the node
  takes.

  A batch carries one to #{@max_batch_ops} operations, and each of them is one of
  the nine write classes: a read belongs in its own frame.
  """
  @spec check_batch(Hoarddb.Wire.Batch.Request.t()) :: :ok
  def check_batch(%{ops: []}) do
    raise Refusal,
      message:
        "a batch carries at least one operation and this one has none. Nothing was sent; " <>
          "send one to #{@max_batch_ops} write operations, or use a RING_KEYED for a single read"
  end

  def check_batch(%{ops: ops}) when is_list(ops) do
    Enum.each(Enum.with_index(ops), fn
      {%{class: class}, index} when is_integer(class) ->
        if not write_class?(class) do
          raise Refusal,
            message:
              "operation #{index} of the batch: operation class 0x#{hex(class)} is not one of " <>
                "the nine write classes, 0x01 (insert) to 0x09 (extend). Nothing was written; " <>
                "send one of those classes"
        end

      {_op, _index} ->
        :ok
    end)

    :ok
  end

  def check_batch(_request), do: :ok

  @doc """
  Refuses a get-many this wire would refuse; returns `:ok` when it is one the node
  takes.

  A get-many reads whole documents and carries no expansion, so a key that asks
  for one is refused with its index named.
  """
  @spec check_get_many(Hoarddb.Wire.GetMany.Request.t()) :: :ok
  def check_get_many(%{reads: reads}) when is_list(reads) do
    count = length(reads)

    Enum.each(Enum.with_index(reads), fn {read, index} ->
      if expands?(read) do
        raise Refusal,
          message:
            "key #{index} of #{count} asks for expand. A get-many does not expand; use " <>
              "GetExpanded for one document, or StoreListExpanded to read a page with the " <>
              "documents its keys name"
      end
    end)

    :ok
  end

  def check_get_many(_request), do: :ok

  @doc "Whether `wire_class` is one of the nine write classes, 0x01 to 0x09."
  @spec write_class?(integer()) :: boolean()
  def write_class?(wire_class), do: wire_class in 1..9

  @doc "Whether `command` is one of the admin commands of `ring-constants.json`."
  @spec admin_command?(String.t()) :: boolean()
  def admin_command?(command), do: command in @admin_commands

  defp unknown_command(command) do
    [last | rest] = Enum.reverse(@admin_commands)
    list = rest |> Enum.reverse() |> Enum.join(", ")

    "cmd #{inspect(command)} is not an admin command. Send one of #{list} or #{last}"
  end

  defp check_alter(%{cmd: "alter_bucket", add: add, drop: drop} = request) do
    cond do
      add == nil or drop == nil ->
        raise CanonicalRefusal,
          message:
            "alter_bucket: add and drop are both required. Send add as an array of " <>
              "{name, type} and drop as an array of field names, either empty"

      add == [] and drop == [] and request.drop_expire != true and
          request.expire_field in [nil, ""] ->
        raise CanonicalRefusal,
          message:
            "alter_bucket: add and drop are both empty, so there is nothing to change. Send " <>
              "a field to add as {name, type}, or the name of a field to drop, or expire_field " <>
              "or drop_expire to change the expiry"

      true ->
        :ok
    end
  end

  defp check_alter(_request), do: :ok

  defp check_seeding_status(%{cmd: "seeding_status", slot: slot} = request) do
    if is_integer(slot) and request.database in [nil, ""] do
      raise CanonicalRefusal,
        message:
          "seeding_status: a slot needs the database it belongs to, and this request names " <>
            "none. Send database with slot, or leave both out"
    end

    :ok
  end

  defp check_seeding_status(_request), do: :ok

  defp check_seeding_slot(%{cmd: command, slot: nil})
       when command in ["seeding_retry", "seeding_forget"] do
    raise CanonicalRefusal,
      message:
        "#{command} needs a slot, #{@slot_min} to #{@slot_max}, and this request has none. " <>
          "Run 'status seeding' to list the slots of this node, then send one of them"
  end

  defp check_seeding_slot(%{cmd: command, slot: slot})
       when command in ["seeding_retry", "seeding_forget"] and is_integer(slot) do
    if slot < @slot_min or slot > @slot_max do
      raise CanonicalRefusal,
        message:
          "#{command}: slot is #{slot} and a slot is #{@slot_min} to #{@slot_max}. Send a " <>
            "slot 'status seeding' lists"
    end

    :ok
  end

  defp check_seeding_slot(_request), do: :ok

  defp check_join(%{cmd: "join", data_addr: data_addr}) do
    address = data_addr || ""
    size = byte_size(address)

    cond do
      size == 0 or size > @max_node_text ->
        raise CanonicalRefusal,
          message:
            "join: data_addr is #{size} bytes and it is 1 to #{@max_node_text}. Send " <>
              "host:port, the address the node serves the cluster on, for example " <>
              "node-b.example:4433"

      true ->
        check_port(address)
    end
  end

  defp check_join(_request), do: :ok

  defp check_port(address) do
    port = port_text(address)

    case Integer.parse(port) do
      {number, ""} when number >= @port_min and number <= @port_max ->
        :ok

      _other ->
        raise CanonicalRefusal,
          message:
            "join: data_addr #{inspect(address)} has port #{inspect(port)} and a port is " <>
              "#{@port_min} to #{@port_max}. Send host:port, for example node-b.example:4433"
    end
  end

  defp port_text(address) do
    if String.contains?(address, ":") do
      address |> String.split(":") |> List.last()
    else
      ""
    end
  end

  defp check_witness("join", _request), do: :ok

  defp check_witness("replace_node", %{witness: true}) do
    raise CanonicalRefusal,
      message:
        "replace_node takes no witness, which only join takes. Remove witness; a node is " <>
          "made a witness when it joins"
  end

  defp check_witness(command, %{witness: true}) do
    raise CanonicalRefusal,
      message:
        "#{command} takes no witness, which only join takes. Remove witness; a node is " <>
          "made a witness when it joins"
  end

  defp check_witness(_command, _request), do: :ok

  # Each command takes the members of its document table and nothing else. A
  # member the caller set that the table does not carry would be dropped without a
  # word, so it is refused by name here.
  defp check_members(%{cmd: command} = request) do
    if Canonical.user_command?(command) do
      :ok
    else
      table = Map.fetch!(@documents, Canonical.admin_document_name(command))
      declared = Enum.map(table["members"], & &1["name"])

      case Enum.find(set_members(request), fn {member, set} ->
             set and member not in declared
           end) do
        nil ->
          :ok

        {member, true} ->
          takes = declared |> Enum.reject(&(&1 == "cmd")) |> Enum.join(" ")

          raise CanonicalRefusal,
            message:
              "#{command} takes only #{takes} and cmd, and this request also sets #{member}. " <>
                "Remove #{member}"
      end
    end
  end

  # Which members the request holds a value for, in the order a refusal names
  # them. A member at its type's zero is what the caller left out, exactly as the
  # encoders read it.
  defp set_members(request) do
    [
      {"database", present_text(request.database)},
      {"name", present_text(request.name)},
      {"bucket", present_text(request.bucket)},
      {"confirm", present_text(request.confirm)},
      {"rf", is_integer(request.rf)},
      {"storage", present_text(request.storage)},
      {"durability", present_text(request.durability)},
      {"fields", request.fields != nil},
      {"aggregates", request.aggregates != nil},
      {"add", request.add != nil},
      {"drop", request.drop != nil},
      {"expire_field", request.expire_field != nil},
      {"expire_paths", request.expire_paths != nil},
      {"drop_expire", request.drop_expire == true},
      {"slot", is_integer(request.slot)},
      {"anyway", request.anyway == true},
      {"expect_bucket_id", is_integer(request.expect_bucket_id)},
      {"node_id", present_text(request.node_id)},
      {"data_addr", present_text(request.data_addr)},
      {"witness", request.witness == true},
      {"accept_loss", request.accept_loss == true},
      {"key_id", request.key_id != nil},
      {"limit", is_integer(request.limit)},
      {"cursor", request.cursor != nil},
      {"to", is_integer(request.to)},
      {"user_name", present_text(request.user_name)},
      {"expect_seq", is_integer(request.expect_seq)},
      {"expect_drop_seq", is_integer(request.expect_drop_seq)},
      {"credential", request.credential != nil},
      {"enabled", request.enabled != nil},
      {"roles", request.roles != nil},
      {"grant", request.grant != nil}
    ]
  end

  defp present_text(nil), do: false
  defp present_text(""), do: false
  defp present_text(_text), do: true

  defp peek_count?(limit), do: is_integer(limit) and limit >= 1 and limit <= @max_peek

  defp expands?(%{options: %{expand: expansions}}),
    do: is_list(expansions) and expansions != []

  defp expands?(_read), do: false

  defp hex(class), do: class |> Integer.to_string(16) |> String.downcase()
end
