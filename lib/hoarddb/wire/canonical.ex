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

defmodule Hoarddb.Wire.Canonical.Refusal do
  @moduledoc """
  A request the canonical writer will not write, and the fix in words.

  Every refusal names the member it is about, so a caller that passed `epoch: 0`
  reads which member the wire leaves out rather than which byte failed.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}
end

defmodule Hoarddb.Wire.Canonical.Expand do
  @moduledoc """
  One expansion of a list read: a field whose values are ids of another bucket.

  `field` is the local scalar field, or `nil` for a store field; `database` and
  `bucket` name the expanded bucket, or `nil` for the request's own; `fields`
  lists the scalar fields of the expanded documents, or `nil` for every field;
  `where` is the equality filter of the expanded read, or `nil` for none.
  """

  defstruct [:field, :database, :bucket, :fields, :where]

  @type t :: %__MODULE__{
          field: String.t() | nil,
          database: String.t() | nil,
          bucket: String.t() | nil,
          fields: [String.t()] | nil,
          where: Hoarddb.Bson.Document.t() | nil
        }
end

defmodule Hoarddb.Wire.Canonical.List do
  @moduledoc """
  A RING_LIST request: a database and bucket, a filter and a page.

  `filter` is one BSON document of equality matches, `fields` the scalar fields to
  return besides the id, `limit` the page size, `cursor` the opaque resume point
  of the previous page, `epoch` the client's table epoch (0 asks the node to
  route), `local` whether a ready copy on the node may answer, and `expand` the
  expansions of the listed documents. A `nil` member is absent from the wire.
  """

  defstruct [:database, :bucket, :filter, :fields, :limit, :cursor, :epoch, :local, :expand]

  @type t :: %__MODULE__{
          database: String.t() | nil,
          bucket: String.t() | nil,
          filter: Hoarddb.Bson.Document.t() | nil,
          fields: [String.t()] | nil,
          limit: integer() | nil,
          cursor: binary() | nil,
          epoch: integer() | nil,
          local: boolean() | nil,
          expand: [Expand.t()] | nil
        }
end

defmodule Hoarddb.Wire.Canonical.Count do
  @moduledoc """
  A RING_COUNT request: a database, a bucket and a filter.

  `filter` is one BSON document of equality matches, or `nil` for every document.
  """

  defstruct [:database, :bucket, :filter]

  @type t :: %__MODULE__{
          database: String.t() | nil,
          bucket: String.t() | nil,
          filter: Hoarddb.Bson.Document.t() | nil
        }
end

defmodule Hoarddb.Wire.Canonical.Field do
  @moduledoc """
  One field a bucket declares: a name, a canonical type word and an optional
  source bucket (`of`), such as `%Field{name: "Author", type: "string", of:
  "Message"}`.
  """

  defstruct [:name, :type, :of]

  @type t :: %__MODULE__{name: String.t() | nil, type: String.t() | nil, of: String.t() | nil}
end

defmodule Hoarddb.Wire.Canonical.Aggregate do
  @moduledoc """
  One maintained aggregate of a store field: the `store`, the `kind` (such as
  `sum` or `count by`), the document `field` it reads and the document `by` it
  groups with, either of the last two absent when the kind does not take it.
  """

  defstruct [:store, :kind, :field, :by]

  @type t :: %__MODULE__{
          store: String.t() | nil,
          kind: String.t() | nil,
          field: String.t() | nil,
          by: String.t() | nil
        }
end

defmodule Hoarddb.Wire.Canonical.Grant do
  @moduledoc """
  One role granted on one database: `role: "reader"`, `db: "app"`.
  """

  defstruct [:role, :db]

  @type t :: %__MODULE__{role: String.t() | nil, db: String.t() | nil}
end

defmodule Hoarddb.Wire.Canonical.Credential do
  @moduledoc """
  The keys a client derives from a password: only these leave the process, never
  the password. `salt` is the salt the client drew, `stored_key` the SHA-256 of
  its client key, `server_key` the HMAC-SHA256 of the salted password and "Server
  Key", and `memory`, `iterations`, `parallelism` the Argon2id parameters.
  """

  defstruct [:algo, :salt, :stored_key, :server_key, :memory, :iterations, :parallelism]

  @type t :: %__MODULE__{
          algo: String.t() | nil,
          salt: binary() | nil,
          stored_key: binary() | nil,
          server_key: binary() | nil,
          memory: integer() | nil,
          iterations: integer() | nil,
          parallelism: integer() | nil
        }
end

defmodule Hoarddb.Wire.Canonical.Admin do
  @moduledoc """
  One RING_ADMIN request. `cmd` decides which members it takes: the members a
  command does not take are absent from the wire whatever the struct holds, and a
  command that needs one of them refuses a `nil` rather than writing a zero.

  A user command (`create_user` and the six beside it) carries its account in
  `user_name`, `expect_seq`, `expect_drop_seq`, `credential`, `enabled`, `roles`
  and `grant` instead of the top-level members.
  """

  defstruct [
    :cmd,
    :database,
    :name,
    :bucket,
    :confirm,
    :rf,
    :storage,
    :durability,
    :fields,
    :aggregates,
    :add,
    :drop,
    :expire_field,
    :expire_paths,
    :drop_expire,
    :slot,
    :anyway,
    :expect_bucket_id,
    :node_id,
    :data_addr,
    :witness,
    :accept_loss,
    :key_id,
    :limit,
    :cursor,
    :to,
    :user_name,
    :expect_seq,
    :expect_drop_seq,
    :credential,
    :enabled,
    :roles,
    :grant
  ]

  @type t :: %__MODULE__{
          cmd: String.t() | nil,
          database: String.t() | nil,
          name: String.t() | nil,
          bucket: String.t() | nil,
          confirm: String.t() | nil,
          rf: integer() | nil,
          storage: String.t() | nil,
          durability: String.t() | nil,
          fields: [Field.t()] | nil,
          aggregates: [Aggregate.t()] | nil,
          add: [Field.t()] | nil,
          drop: [String.t()] | nil,
          expire_field: String.t() | nil,
          expire_paths: [{String.t(), String.t()}] | nil,
          drop_expire: boolean() | nil,
          slot: integer() | nil,
          anyway: boolean() | nil,
          expect_bucket_id: integer() | nil,
          node_id: String.t() | nil,
          data_addr: String.t() | nil,
          witness: boolean() | nil,
          accept_loss: boolean() | nil,
          key_id: String.t() | nil,
          limit: integer() | nil,
          cursor: binary() | nil,
          to: integer() | nil,
          user_name: String.t() | nil,
          expect_seq: integer() | nil,
          expect_drop_seq: integer() | nil,
          credential: Credential.t() | nil,
          enabled: boolean() | nil,
          roles: [Grant.t()] | nil,
          grant: Grant.t() | nil
        }
end

defmodule Hoarddb.Wire.Canonical do
  @moduledoc """
  The canonical BSON bodies of RING_LIST (218), RING_COUNT (219) and RING_ADMIN
  (221): members in the order of the document table that
  `Hoarddb.Wire.Constants.documents/0` carries, each its own type, an optional
  member absent rather than written at its zero, and a required array written even
  when it is empty.

  The order is the node's: it re-encodes a request and compares, so a member out of
  place is a refusal rather than a slow path. Nothing here guesses a place — the
  tables are compiled in from `ring-constants.json`, and a member the table does
  not have is refused by name.

  The seven user commands are the exception: `ring-constants.json` gives them no
  document table, so their member order is written out here and held by a test.
  """

  alias Hoarddb.Bson.Document
  alias Hoarddb.Bson.Value
  alias Hoarddb.Bson.Writer
  alias Hoarddb.Wire.Canonical
  alias Hoarddb.Wire.Canonical.Admin
  alias Hoarddb.Wire.Canonical.Count
  alias Hoarddb.Wire.Canonical.Credential
  alias Hoarddb.Wire.Canonical.List
  alias Hoarddb.Wire.Constants
  alias Hoarddb.Wire.Intents

  @list_document "ringListDoc"
  @count_document "ringCountDoc"

  @documents Constants.documents() |> Map.new(&{&1["name"], &1})
  @max_name Constants.limits()["MaxName"]

  @user_commands [
    "create_user",
    "alter_user",
    "drop_user",
    "grant_role",
    "revoke_role",
    "show_users",
    "describe_user"
  ]

  @doc "The document table of a RING_LIST body."
  @spec list_document_name() :: String.t()
  def list_document_name, do: @list_document

  @doc "The document table of a RING_COUNT body."
  @spec count_document_name() :: String.t()
  def count_document_name, do: @count_document

  @doc """
  Whether `cmd` is one of the seven user commands, whose member order the wire
  writes itself because `ring-constants.json` gives them no document table.
  """
  @spec user_command?(String.t()) :: boolean()
  def user_command?(cmd), do: cmd in @user_commands

  @admin_documents %{
    "create_database" => "adminCreateDatabaseDoc",
    "create_bucket" => "adminCreateBucketDoc",
    "alter_bucket" => "adminAlterDoc",
    "describe_bucket" => "adminDescribeDoc",
    "drop_bucket" => "adminDropDoc",
    "show_buckets" => "adminShowDoc",
    "show_databases" => "adminShowDatabasesDoc",
    "describe_database" => "adminShowDoc",
    "describe_node" => "adminNodeRequestDoc",
    "upgrade_status" => "adminNodeRequestDoc",
    "alter_database" => "adminAlterDatabaseDoc",
    "sync_database" => "adminSyncDatabaseDoc",
    "seeding_status" => "adminSeedingStatusDoc",
    "seeding_retry" => "adminSeedingActionDoc",
    "seeding_forget" => "adminSeedingActionDoc",
    "join" => "adminMemberJoinDoc",
    "promote" => "adminMemberNodeDoc",
    "leave" => "adminMemberNodeDoc",
    "remove_node" => "adminMemberRemoveDoc",
    "replace_node" => "adminMemberReplaceDoc",
    "finalize" => "adminFinalizeDoc"
  }

  @doc """
  The document table of the RING_ADMIN command `cmd`.

  A user command has none: its body is written by `encode_admin/1`'s own layout.
  """
  @spec admin_document_name(String.t()) :: String.t()
  def admin_document_name(cmd) when is_binary(cmd) do
    case Map.fetch(@admin_documents, cmd) do
      {:ok, document} ->
        document

      :error ->
        raise Canonical.Refusal,
          message:
            "#{inspect(cmd)} has no admin document table: it is a user command or not a " <>
              "RING_ADMIN command. Fix: ask user_command?/1 first, or send one of the create, " <>
              "describe, show, alter, drop, seeding, membership, upgrade or finalize commands " <>
              "of ring-constants.json's admin_command words."
    end
  end

  @doc """
  The canonical bytes of one document of the table `document_name`, from
  `members`: a map of member name to a plain term, where a string is a binary, a
  number an integer or a float, a binary member a binary, a document member a
  `Hoarddb.Bson.Document`, and an array member a list of those.

  A member the table does not carry is refused, and so is an optional member given
  at its zero: the wire's bytes for it are absence, and a written default is what
  the node re-encodes differently.
  """
  @spec write(String.t(), %{optional(String.t()) => term()}) :: binary()
  def write(document_name, members) when is_map(members) do
    document_name |> table() |> build(members) |> Writer.write()
  end

  @doc "The canonical RING_LIST body of `request`."
  @spec encode_list(List.t()) :: binary()
  def encode_list(%List{} = request) do
    Intents.check_list(request)

    write(@list_document, %{
      "database" => request.database,
      "bucket" => request.bucket,
      "filter" => request.filter,
      "fields" => presence(request.fields),
      "limit" => request.limit,
      "cursor" => request.cursor,
      "epoch" => request.epoch,
      "local" => request.local,
      "expand" => expand_members(request.expand)
    })
  end

  @doc "The canonical RING_COUNT body of `request`."
  @spec encode_count(Count.t()) :: binary()
  def encode_count(%Count{} = request) do
    write(@count_document, %{
      "database" => request.database,
      "bucket" => request.bucket,
      "filter" => request.filter
    })
  end

  @doc """
  The canonical RING_ADMIN body of `request`, whose `cmd` decides the members it
  takes.

  A member the command does not take is absent from the bytes, and a member it
  needs is refused rather than written as a zero.
  """
  @spec encode_admin(Admin.t()) :: binary()
  def encode_admin(%Admin{cmd: cmd} = request) when is_binary(cmd) and cmd != "" do
    Intents.check_admin(request)

    if user_command?(cmd) do
      request |> user_pairs() |> Document.new() |> Writer.write()
    else
      write(admin_document_name(cmd), admin_members(request))
    end
  end

  def encode_admin(%Admin{}) do
    raise Canonical.Refusal,
      message:
        "The admin command is empty. Fix: set cmd to the command to send, such as " <>
          "\"create_database\" or \"join\"."
  end

  defp table(document_name) do
    case Map.fetch(@documents, document_name) do
      {:ok, table} ->
        table

      :error ->
        raise Canonical.Refusal,
          message:
            "The ring constants have no document named #{inspect(document_name)}. Fix: use a " <>
              "table of ring-constants.json's documents, such as #{@list_document}."
    end
  end

  defp build(table, members) do
    names = Enum.map(table["members"], & &1["name"])
    unknown = Map.keys(members) -- names

    if unknown != [] do
      raise Canonical.Refusal,
        message:
          "#{inspect(hd(unknown))} is not a member of #{table["name"]}, which holds " <>
            "[#{Enum.join(names, ", ")}]. Fix: remove it, or set the member the table carries."
    end

    entries =
      Enum.flat_map(table["members"], fn member ->
        case Map.fetch(members, member["name"]) do
          {:ok, nil} -> absent(member, table["name"])
          :error -> absent(member, table["name"])
          {:ok, given} -> present(member, table["name"], given)
        end
      end)

    Document.new(entries)
  end

  defp absent(member, table_name) do
    cond do
      member["optional"] == true ->
        []

      member["type"] == "array" and member["written_when_empty"] == true ->
        [{member["name"], Value.array([])}]

      true ->
        raise Canonical.Refusal,
          message:
            "The member #{inspect(member["name"])} of #{table_name} is required and was not " <>
              "given. Fix: set it; the wire does not default it away."
    end
  end

  defp present(member, table_name, given) do
    if member["optional"] == true and member["present_zero_written"] != true and
         zero?(member["type"], given) do
      raise Canonical.Refusal,
        message:
          "The member #{inspect(member["name"])} of #{table_name} is optional and is absent on " <>
            "the wire, not written as its zero. Fix: leave it nil to omit it, or give it a " <>
            "value the node can act on."
    end

    [{member["name"], wire_value(member, table_name, given)}]
  end

  defp wire_value(%{"type" => "string"} = member, table_name, given) when is_binary(given) do
    Value.string(name!("the #{inspect(member["name"])} member of #{table_name}", given))
  end

  defp wire_value(%{"type" => "int32"} = member, _table_name, given) when is_integer(given) do
    Value.int32(int!(member, given, -2_147_483_648, 2_147_483_647, "an int32"))
  end

  defp wire_value(%{"type" => "int64"} = member, _table_name, given) when is_integer(given) do
    Value.int64(
      int!(member, given, -9_223_372_036_854_775_808, 9_223_372_036_854_775_807, "an int64")
    )
  end

  defp wire_value(%{"type" => "double"}, _table_name, given) when is_float(given) do
    Value.double(given)
  end

  defp wire_value(%{"type" => "bool"}, _table_name, given) when is_boolean(given) do
    Value.boolean(given)
  end

  defp wire_value(%{"type" => "binary"}, _table_name, given) when is_binary(given) do
    Value.binary(0, given)
  end

  defp wire_value(%{"type" => "document"}, _table_name, %Document{} = given) do
    Value.document(given)
  end

  defp wire_value(%{"type" => "array"} = member, table_name, given) when is_list(given) do
    Value.array(element_values(member, table_name, given))
  end

  defp wire_value(member, _table_name, given) do
    raise Canonical.Refusal,
      message:
        "The member #{inspect(member["name"])} is #{member["type"]} and was given " <>
          "#{inspect(given)}. Fix: pass #{wanted(member["type"])}."
  end

  defp element_values(member, table_name, elements) do
    case member["element_document"] do
      nil ->
        element_type = %{"name" => member["name"], "type" => member["element"]}
        Enum.map(elements, &wire_value(element_type, table_name, &1))

      document_name ->
        Enum.map(elements, fn element ->
          Value.document(build(table(document_name), element_members(element, member)))
        end)
    end
  end

  defp element_members(element, _member) when is_map(element) and not is_struct(element) do
    element
  end

  defp element_members(element, member) do
    raise Canonical.Refusal,
      message:
        "An element of #{inspect(member["name"])} is #{inspect(element)} and each element is a " <>
          "document. Fix: pass a map of the element document's members for each element."
  end

  defp int!(member, given, min, max, width) do
    if given < min or given > max do
      raise Canonical.Refusal,
        message:
          "The member #{inspect(member["name"])} is #{width} and #{given} does not fit. Fix: " <>
            "pass a number from #{min} to #{max}."
    end

    given
  end

  defp wanted("string"), do: "a string"
  defp wanted("int32"), do: "an int32, a number from -2147483648 to 2147483647"
  defp wanted("int64"), do: "an int64"
  defp wanted("double"), do: "a float"
  defp wanted("bool"), do: "a boolean"
  defp wanted("binary"), do: "bytes"
  defp wanted("document"), do: "a Hoarddb.Bson.Document"
  defp wanted("array"), do: "a list"
  defp wanted(other), do: "a value of the type the table calls #{other}"

  defp zero?("string", given), do: given == ""
  defp zero?("int32", given), do: given === 0
  defp zero?("int64", given), do: given === 0
  defp zero?("double", given), do: given === 0.0
  defp zero?("bool", given), do: given === false
  defp zero?("binary", given), do: given == <<>>
  defp zero?("array", given), do: given == []
  defp zero?(_type, _given), do: false

  # A string on this wire is a name or a word: empty cannot mean anything, and
  # one longer than MaxName cannot be read back.
  defp name!(what, given) when is_binary(given) do
    size = byte_size(given)

    cond do
      size == 0 ->
        raise Canonical.Refusal,
          message: "The #{what} is empty. Fix: name it; the wire has no empty name."

      size > @max_name ->
        raise Canonical.Refusal,
          message:
            "The #{what} is #{size} bytes and the wire takes 1 to #{@max_name}. " <>
              "Fix: shorten it."

      true ->
        given
    end
  end

  defp name!(what, nil) do
    raise Canonical.Refusal,
      message: "The #{what} is missing. Fix: set it; the wire has no absent name."
  end

  defp presence(nil), do: nil
  defp presence([]), do: nil
  defp presence(member), do: member

  defp presence_text(nil), do: nil
  defp presence_text(""), do: nil
  defp presence_text(text), do: text

  defp only_true(true), do: true
  defp only_true(_flag), do: nil

  defp expand_members(nil), do: nil
  defp expand_members([]), do: nil

  defp expand_members(expansions) do
    Enum.map(expansions, fn %Canonical.Expand{} = expansion ->
      %{
        "field" => expansion.field,
        "database" => expansion.database,
        "bucket" => expansion.bucket,
        "fields" => presence(expansion.fields),
        "where" => expansion.where
      }
    end)
  end

  defp admin_members(%Admin{cmd: "create_database"} = request) do
    %{
      "cmd" => request.cmd,
      "name" => request.name,
      "rf" => create_rf(request.rf),
      "storage" => presence_text(request.storage),
      "durability" => presence_text(request.durability)
    }
  end

  defp admin_members(%Admin{cmd: "create_bucket"} = request) do
    %{
      "cmd" => request.cmd,
      "database" => request.database,
      "name" => request.name,
      "fields" => field_elements(request.fields),
      "aggregates" => aggregate_elements(request.aggregates),
      "expire_field" => presence_text(request.expire_field),
      "expire_paths" => expire_path_elements(request.expire_paths)
    }
  end

  defp admin_members(%Admin{cmd: "alter_bucket"} = request) do
    %{
      "cmd" => request.cmd,
      "database" => request.database,
      "bucket" => request.bucket,
      "add" => field_elements(request.add),
      "drop" => request.drop || [],
      "expire_field" => presence_text(request.expire_field),
      "drop_expire" => only_true(request.drop_expire)
    }
  end

  defp admin_members(%Admin{cmd: "describe_bucket"} = request) do
    %{"cmd" => request.cmd, "database" => request.database, "bucket" => request.bucket}
  end

  defp admin_members(%Admin{cmd: "drop_bucket"} = request) do
    cond do
      request.confirm in [nil, ""] ->
        raise Canonical.Refusal,
          message:
            "The confirm name is empty. Fix: pass the bucket name again, so a drop reads its " <>
              "target from one place: confirm: #{inspect(request.bucket)}."

      request.confirm != request.bucket ->
        raise Canonical.Refusal,
          message:
            "The confirm name is #{inspect(request.confirm)} and the bucket is " <>
              "#{inspect(request.bucket)}. Fix: pass the same name twice."

      true ->
        %{
          "cmd" => request.cmd,
          "database" => request.database,
          "bucket" => request.bucket,
          "confirm" => request.confirm,
          "expect_bucket_id" => bucket_id_text(request.expect_bucket_id)
        }
    end
  end

  defp admin_members(%Admin{cmd: "show_buckets"} = request) do
    %{
      "cmd" => request.cmd,
      "database" => request.database,
      "limit" => page_limit(request.limit),
      "cursor" => request.cursor
    }
  end

  defp admin_members(%Admin{cmd: "show_databases"} = request) do
    %{"cmd" => request.cmd, "limit" => page_limit(request.limit), "cursor" => request.cursor}
  end

  defp admin_members(%Admin{cmd: "describe_database"} = request) do
    %{
      "cmd" => request.cmd,
      "database" => request.database,
      "limit" => page_limit(request.limit),
      "cursor" => request.cursor
    }
  end

  defp admin_members(%Admin{cmd: cmd} = request)
       when cmd in ["describe_node", "upgrade_status"] do
    %{"cmd" => request.cmd}
  end

  defp admin_members(%Admin{cmd: "alter_database"} = request) do
    durability = presence_text(request.durability)

    cond do
      is_integer(request.rf) and request.rf < 1 ->
        raise Canonical.Refusal,
          message:
            "The replication factor is #{request.rf}. Fix: send the factor to raise the " <>
              "database to, 1 or more."

      is_integer(request.rf) ->
        %{"cmd" => request.cmd, "database" => request.database, "rf" => request.rf}

      durability != nil ->
        %{"cmd" => request.cmd, "database" => request.database, "durability" => durability}

      true ->
        raise Canonical.Refusal,
          message:
            "The alter sets neither a replication factor nor a durability. Fix: set rf to the " <>
              "factor to raise the database to, or durability to \"durable\" or \"buffered\"."
    end
  end

  defp admin_members(%Admin{cmd: "sync_database"} = request) do
    %{"cmd" => request.cmd, "database" => request.database}
  end

  defp admin_members(%Admin{cmd: "seeding_status"} = request) do
    %{
      "cmd" => request.cmd,
      "database" => presence_text(request.database),
      "slot" => request.slot,
      "limit" => request.limit,
      "cursor" => request.cursor
    }
  end

  defp admin_members(%Admin{cmd: cmd} = request)
       when cmd in ["seeding_retry", "seeding_forget"] do
    if request.anyway == true and cmd != "seeding_forget" do
      raise Canonical.Refusal,
        message:
          "#{inspect(cmd)} takes no anyway, which only seeding_forget takes. Fix: clear it."
    end

    %{
      "cmd" => request.cmd,
      "database" => request.database,
      "slot" => request.slot,
      "anyway" => only_true(request.anyway)
    }
  end

  defp admin_members(%Admin{cmd: "join"} = request) do
    %{
      "cmd" => request.cmd,
      "node_id" => request.node_id,
      "data_addr" => request.data_addr,
      "witness" => only_true(request.witness),
      "key_id" => presence_text(request.key_id)
    }
  end

  defp admin_members(%Admin{cmd: cmd} = request) when cmd in ["promote", "leave"] do
    %{"cmd" => request.cmd, "node_id" => request.node_id}
  end

  defp admin_members(%Admin{cmd: "remove_node"} = request) do
    %{
      "cmd" => request.cmd,
      "node_id" => request.node_id,
      "accept_loss" => only_true(request.accept_loss)
    }
  end

  defp admin_members(%Admin{cmd: "replace_node"} = request) do
    %{
      "cmd" => request.cmd,
      "node_id" => request.node_id,
      "data_addr" => request.data_addr,
      "accept_loss" => only_true(request.accept_loss),
      "key_id" => presence_text(request.key_id)
    }
  end

  defp admin_members(%Admin{cmd: "finalize"} = request) do
    %{"cmd" => request.cmd, "to" => request.to}
  end

  # A replication factor of 0 is the caller saying "the node's default": the wire
  # distinguishes it from the absent member, so it is left out here.
  defp create_rf(nil), do: nil
  defp create_rf(0), do: nil

  defp create_rf(rf) when rf < 0 do
    raise Canonical.Refusal,
      message:
        "The replication factor is #{rf}. Fix: use 1 or more, or leave rf nil for the node's " <>
          "default."
  end

  defp create_rf(rf), do: rf

  defp page_limit(nil), do: nil
  defp page_limit(0), do: nil
  defp page_limit(limit), do: limit

  # A bucket id rides as its 16 lowercase hex digits, and 0 is the absent member.
  defp bucket_id_text(nil), do: nil
  defp bucket_id_text(0), do: nil

  defp bucket_id_text(id) when is_integer(id) and id > 0 and id <= 0xFFFFFFFFFFFFFFFF do
    id |> Integer.to_string(16) |> String.pad_leading(16, "0") |> String.downcase()
  end

  defp bucket_id_text(id) do
    raise Canonical.Refusal,
      message:
        "The bucket id is #{inspect(id)} and an id is 1 to 2^64-1. Fix: pass the id a reply " <>
          "carries, or leave it nil for any bucket under the name."
  end

  defp field_elements(nil), do: []

  defp field_elements(fields) do
    Enum.map(fields, fn %Canonical.Field{} = field ->
      %{"name" => field.name, "type" => field.type, "of" => presence_text(field.of)}
    end)
  end

  defp aggregate_elements(nil), do: nil
  defp aggregate_elements([]), do: nil

  defp aggregate_elements(aggregates) do
    Enum.map(aggregates, fn %Canonical.Aggregate{} = aggregate ->
      %{
        "store" => aggregate.store,
        "kind" => aggregate.kind,
        "field" => presence_text(aggregate.field),
        "by" => presence_text(aggregate.by)
      }
    end)
  end

  defp expire_path_elements(nil), do: nil
  defp expire_path_elements([]), do: nil

  defp expire_path_elements(paths) do
    Enum.map(paths, fn {field, path} -> %{"field" => field, "path" => path} end)
  end

  defp user_pairs(%Admin{cmd: "create_user"} = request) do
    [
      {"cmd", Value.string(request.cmd)},
      {"name", Value.string(name!("user name", request.user_name))},
      {"expect_drop_seq", Value.int64(request.expect_drop_seq || 0)},
      {"roles", roles(request.roles)},
      {"credential", Value.document(credential_document(request.credential))}
    ]
  end

  defp user_pairs(%Admin{cmd: "alter_user"} = request) do
    if request.credential == nil and request.enabled == nil and request.roles == nil do
      raise Canonical.Refusal,
        message:
          "alter_user changes nothing. Fix: set credential, enabled or roles, or drop the call."
    end

    [
      {"cmd", Value.string(request.cmd)},
      {"name", Value.string(name!("user name", request.user_name))}
    ] ++
      int64_pair("expect_seq", request.expect_seq) ++
      credential_pair(request.credential) ++
      boolean_pair("enabled", request.enabled) ++
      roles_pair(request.roles)
  end

  defp user_pairs(%Admin{cmd: "drop_user"} = request) do
    [
      {"cmd", Value.string(request.cmd)},
      {"name", Value.string(name!("user name", request.user_name))}
    ] ++ int64_pair("expect_seq", request.expect_seq)
  end

  defp user_pairs(%Admin{cmd: cmd} = request) when cmd in ["grant_role", "revoke_role"] do
    [
      {"cmd", Value.string(request.cmd)},
      {"name", Value.string(name!("user name", request.user_name))}
    ] ++ int64_pair("expect_seq", request.expect_seq) ++ grant_pairs(request.grant, request.cmd)
  end

  defp user_pairs(%Admin{cmd: "show_users"} = request) do
    [{"cmd", Value.string(request.cmd)}]
  end

  defp user_pairs(%Admin{cmd: "describe_user"} = request) do
    [
      {"cmd", Value.string(request.cmd)},
      {"name", Value.string(name!("user name", request.user_name))}
    ]
  end

  defp int64_pair(_name, nil), do: []
  defp int64_pair(name, number), do: [{name, Value.int64(number)}]

  defp boolean_pair(_name, nil), do: []
  defp boolean_pair(name, flag), do: [{name, Value.boolean(flag)}]

  defp credential_pair(nil), do: []

  defp credential_pair(%Credential{} = credential) do
    [{"credential", Value.document(credential_document(credential))}]
  end

  defp roles_pair(nil), do: []
  defp roles_pair(grants), do: [{"roles", roles(grants)}]

  defp grant_pairs(nil, cmd) do
    raise Canonical.Refusal,
      message:
        "#{cmd} carries no grant. Fix: set grant to the role and the database it is granted on."
  end

  defp grant_pairs(%Canonical.Grant{} = grant, _cmd) do
    [
      {"role", Value.string(name!("role", grant.role))},
      {"db", Value.string(name!("database", grant.db))}
    ]
  end

  defp roles(nil) do
    raise Canonical.Refusal,
      message:
        "create_user carries no roles. Fix: set roles to the account's grants, empty for none."
  end

  defp roles(grants) when is_list(grants) do
    Value.array(
      Enum.map(grants, fn %Canonical.Grant{} = grant ->
        Value.document(
          Document.new([
            {"role", Value.string(name!("role", grant.role))},
            {"db", Value.string(name!("database", grant.db))}
          ])
        )
      end)
    )
  end

  defp credential_document(nil) do
    raise Canonical.Refusal,
      message:
        "create_user carries no credential. Fix: set credential to the stored keys derived " <>
          "from the password; never send the password."
  end

  defp credential_document(%Credential{} = credential) do
    Document.new([
      {"algo", Value.string(name!("credential algorithm", credential.algo))},
      {"salt", Value.binary(0, bytes!("salt", credential.salt))},
      {"stored_key", Value.binary(0, bytes!("stored key", credential.stored_key))},
      {"server_key", Value.binary(0, bytes!("server key", credential.server_key))},
      {"memory", Value.int64(credential.memory)},
      {"iterations", Value.int64(credential.iterations)},
      {"parallelism", Value.int32(credential.parallelism)}
    ])
  end

  defp bytes!(_what, given) when is_binary(given), do: given

  defp bytes!(what, given) do
    raise Canonical.Refusal,
      message:
        "The #{what} is #{inspect(given)} and the wire carries bytes. Fix: pass the bytes the " <>
          "client derived."
  end
end
