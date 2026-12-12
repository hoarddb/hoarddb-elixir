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

defmodule Hoarddb.Conformance.Held do
  @moduledoc """
  The run-or-held registry of the conformance corpus.

  Every row is either run by a named test (`run/3`) or held by a registered
  `Hoarddb.Conformance.Held.Rule` (`hold/3`); a row with neither is reported by
  `uncovered/2`, which is what keeps a newly added vector from passing unnoticed.

  A rule carries the number of rows it holds, so a hold that quietly widens, or a
  row that silently moves from a run to a hold, fails the run-or-held gate instead
  of passing as a bigger number.
  """

  defmodule Rule do
    @moduledoc "One named reason a corpus row waits, and the number of rows it holds."

    @enforce_keys [:name, :reason, :row_count]
    defstruct [:name, :reason, :row_count]

    @type t :: %__MODULE__{name: String.t(), reason: String.t(), row_count: non_neg_integer()}
  end

  @type disposition :: {:run_by, String.t()} | {:held_by, String.t()}
  @type t :: %__MODULE__{
          rules: %{optional(String.t()) => Rule.t()},
          dispositions: %{optional(String.t()) => disposition()}
        }

  defstruct rules: %{}, dispositions: %{}

  @doc "An empty registry."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Registers the rule `name` with `reason`, to hold `row_count` rows, and returns the
  registry. Fetch the rule with `rule/2` to hold rows with it.
  """
  @spec rule(t(), String.t(), String.t(), non_neg_integer()) :: t()
  def rule(%__MODULE__{rules: rules} = held, name, reason, row_count) do
    if not is_binary(name) or String.trim(name) == "" do
      raise ArgumentError, "A held rule needs a name, such as \"uri-phase-2\"."
    end

    if not is_binary(reason) or String.trim(reason) == "" do
      raise ArgumentError,
            "Held rule #{inspect(name)} needs a reason: what is held, and what lifts the hold."
    end

    if not is_integer(row_count) or row_count < 0 do
      raise ArgumentError,
            "Held rule #{inspect(name)} needs the number of rows it holds, found " <>
              "#{inspect(row_count)}. Fix: pass a count of zero or more rows."
    end

    if Map.has_key?(rules, name) do
      raise ArgumentError,
            "Held rule #{inspect(name)} is already registered. Fix: reuse the rule that " <>
              "Held.rule/4 returned."
    end

    rule = %Rule{name: name, reason: reason, row_count: row_count}
    %{held | rules: Map.put(rules, name, rule)}
  end

  @doc "The registered rule `name`."
  @spec rule(t(), String.t()) :: Rule.t()
  def rule(%__MODULE__{rules: rules}, name) do
    case Map.fetch(rules, name) do
      {:ok, rule} ->
        rule

      :error ->
        raise ArgumentError,
              "Held rule #{inspect(name)} is not registered. Fix: register it first with " <>
                "Held.rule(held, #{inspect(name)}, \"why the rows wait\", how_many_rows), then " <>
                "hold rows with the rule it returns."
    end
  end

  @doc "Every registered rule, by name."
  @spec rules(t()) :: [Rule.t()]
  def rules(%__MODULE__{rules: rules}) do
    rules |> Map.values() |> Enum.sort_by(& &1.name)
  end

  @doc "Records that the test `test_name` runs the row `row`."
  @spec run(t(), String.t(), String.t()) :: t()
  def run(%__MODULE__{} = held, row, test_name) do
    if not is_binary(test_name) or String.trim(test_name) == "" do
      raise ArgumentError, "Row #{inspect(row)} needs the name of the test that runs it."
    end

    register(held, row, {:run_by, test_name})
  end

  @doc "Records that the registered rule `rule` holds the row `row`."
  @spec hold(t(), String.t(), Rule.t()) :: t()
  def hold(%__MODULE__{rules: rules} = held, row, %Rule{} = rule) do
    unless Map.get(rules, rule.name) == rule do
      raise ArgumentError,
            "Held rule #{inspect(rule.name)} is not registered. Fix: register it first with " <>
              "Held.rule(held, #{inspect(rule.name)}, \"why the rows wait\", " <>
              "#{rule.row_count}), then hold rows with the rule it returns."
    end

    register(held, row, {:held_by, rule.name})
  end

  @doc "The rows of `rows` that are neither run nor held, in the order given, once each."
  @spec uncovered(t(), [String.t()]) :: [String.t()]
  def uncovered(%__MODULE__{dispositions: dispositions}, rows) do
    rows
    |> Enum.uniq()
    |> Enum.reject(&Map.has_key?(dispositions, &1))
  end

  @doc "How many rows the rule `rule_name` holds."
  @spec held_count(t(), String.t()) :: non_neg_integer()
  def held_count(%__MODULE__{dispositions: dispositions}, rule_name) do
    Enum.count(dispositions, fn {_row, disposition} -> disposition == {:held_by, rule_name} end)
  end

  defp register(%__MODULE__{dispositions: dispositions} = held, row, disposition) do
    if not is_binary(row) or String.trim(row) == "" do
      raise ArgumentError,
            "A corpus row needs a key, such as \"driver-vectors/v1.json:ring list one bucket\"."
    end

    case Map.fetch(dispositions, row) do
      {:ok, existing} ->
        raise ArgumentError,
              "Row #{inspect(row)} is already #{describe(existing)}. Fix: give each row " <>
                "exactly one disposition."

      :error ->
        %{held | dispositions: Map.put(dispositions, row, disposition)}
    end
  end

  defp describe({:run_by, test_name}), do: "run by #{test_name}"
  defp describe({:held_by, rule_name}), do: "held by \"#{rule_name}\""
end

defmodule Hoarddb.Conformance.Corpus do
  @moduledoc """
  The catalogue of every row of every vector file under `testdata/`.

  `rows/0` lists every row of every file, so a row added to the corpus is a row this
  catalogue does not know yet and the run-or-held gate fails until someone decides
  about it. `registry/0` holds the decision: the test that replays each row, or the
  rule that holds it.
  """

  alias Hoarddb.Conformance.Held
  alias Hoarddb.Conformance.Testdata

  defmodule Row do
    @moduledoc """
    One corpus row: the key it is registered under, its file, its own name and the
    JSON it was read from, which is what the registry reads to decide about it.
    """

    @enforce_keys [:key, :file, :name]
    defstruct [:key, :file, :name, :data]

    @type t :: %__MODULE__{
            key: String.t(),
            file: String.t(),
            name: String.t(),
            data: term()
          }
  end

  @files [
    "bson-vectors/v1.json",
    "driver-vectors/consume-constants.json",
    "driver-vectors/ring-constants.json",
    "driver-vectors/ring-inputs.json",
    "driver-vectors/ring-routing.json",
    "driver-vectors/scram-argon2id.json",
    "driver-vectors/server-limits.json",
    "driver-vectors/v1.json",
    "trust-vectors/v1.json",
    "uri-vectors/v1.json"
  ]

  @ring_constant_sections [
    "opcodes",
    "write_classes",
    "read_classes",
    "verbs",
    "update_operators",
    "key_tags",
    "aggregate_kinds",
    "metrics",
    "codes",
    "limits",
    "documents"
  ]

  @doc "Every vector file the catalogue enumerates, relative to the testdata root."
  @spec files() :: [String.t()]
  def files, do: @files

  # The reply-direction refusals whose rule is a topology body: the member blobs and
  # the slot table. The phase-1a reply decoder reads one RING_REPLY envelope; the
  # topology reader is phase 2, so these rows are held rather than replayed.
  @topology_reply_rows [
    "ring topology reply refused: members out of order",
    "ring topology reply refused: an extra member",
    "ring topology reply refused: a reserved flag bit",
    "ring topology reply refused: a witness that is also ranked",
    "ring topology reply refused: an empty witnesses blob",
    "ring topology reply refused: a widened integer",
    "ring topology reply refused: a non-canonical varint",
    "ring topology reply refused: a truncated table",
    "ring topology reply refused: a padded table",
    "ring topology reply refused: unchanged with blobs"
  ]

  # The reply-direction refusals whose rule is what the members mean together: an
  # extra member a lenient reader keeps, a member written at its zero, a seeding
  # state, a user change's drop sequence or a version ordering. Those checks land
  # with phase 2's admin and change replies.
  @reply_semantics_rows [
    "ring reply refused: an extra member",
    "ring reply refused: a written default",
    "ring admin reply refused: an unknown seeding state",
    "ring admin reply refused: show_users without user_drop_seq",
    "ring admin reply refused: a user change reply with a list",
    "ring admin reply refused: a next version that is not above the cluster version"
  ]

  @doc "The reply-direction refusals that carry a topology body, held by `topology-reply`."
  @spec topology_reply_rows() :: [String.t()]
  def topology_reply_rows, do: @topology_reply_rows

  @doc "The reply-direction refusals about what the members mean, held by `reply-semantics`."
  @spec reply_semantics_rows() :: [String.t()]
  def reply_semantics_rows, do: @reply_semantics_rows

  @doc "Every row of every catalogued file."
  @spec rows() :: [Row.t()]
  def rows do
    Enum.flat_map(@files, &rows_of/1)
  end

  # Every rule the catalogue holds, the exact number of rows it holds and what
  # lifts the hold. The counts are the ones this driver was written for: a row that
  # moves between a run and a hold fails instead of passing as a bigger number.
  @held_rules %{
    "uri-phase-2" =>
      {48,
       "The URI vectors are phase 2 (spec section 1, owner ruling 5): nothing here reads a " <>
         "connection URI."},
    "server-canonical" =>
      {43,
       "The bytes are a request no typed caller can write: a reordered member, a widened " <>
         "integer, a written default, an extra member, a truncated body or a trailing byte. " <>
         "The request reader that refuses them is phase 2, so phase 1a records the row " <>
         "instead of replaying it."},
    "no-request-codec" =>
      {4,
       "RING_TOPOLOGY is node to node: no driver forms a topology request, so its refused " <>
         "requests wait for the topology reader of phase 2."},
    "not-a-ring-request" =>
      {2,
       "CLUSTER_PROBE is node to node and no driver sends it, so its refused requests have " <>
         "no caller to replay them."},
    "topology-reply" =>
      {10,
       "The reply carries a topology body (the member blobs and the slot table). The " <>
         "phase-1a reply decoder reads one RING_REPLY envelope; the topology reader is " <>
         "phase 2."},
    "reply-semantics" =>
      {6,
       "The reply is refused on what its members mean together: an extra member a lenient " <>
         "reader keeps, a member written at its zero, a seeding state, a user change's drop " <>
         "sequence or a version ordering. Those checks land with phase 2's admin and change " <>
         "replies."},
    "auth-fail-phase-1b" =>
      {6, "The AUTH_FAIL frame's decoder lands with the login of phase 1b (step E15)."},
    "login-phase-1b" =>
      {11,
       "The AUTH and session exchanges are replayed by the login and connection of phase " <>
         "1b (step E15)."},
    "certificate-fingerprint" =>
      {2,
       "The row fingerprints the subject public key inside a certificate PEM; no phase-1a " <>
         "code parses a certificate, and the trust work that does lifts this hold."},
    "scram-e14" =>
      {16,
       "The SCRAM and Argon2id rows are replayed by step E14 of phase 1a; nothing in E11 " <>
         "reads them."}
  }

  @doc """
  The registry of dispositions: which test runs each row, and which rule holds the
  rest.

  Every row of every catalogued file is either run by the test that replays it or
  held by a rule that says what is held and what lifts the hold. A rule carries the
  number of rows it holds, so a hold that widens or a row that silently moves from a
  run to a hold fails the run-or-held gate instead of passing as a bigger number.
  """
  @spec registry() :: Held.t()
  def registry do
    rules =
      Enum.reduce(@held_rules, Held.new(), fn {name, {count, reason}}, held ->
        Held.rule(held, name, reason, count)
      end)

    intents = intent_names()

    Enum.reduce(rows(), rules, fn row, held -> disposition(held, row, intents) end)
  end

  # The rows of ring-inputs.json's `intents`: the same request, refused on a form a
  # typed caller can build. Correlated by name with the `refuse` rows of v1.json so
  # the catalogue runs them with the intent test rather than holding them.
  defp intent_names do
    "driver-vectors/ring-inputs.json"
    |> Testdata.load()
    |> Map.fetch!("intents")
    |> MapSet.new(& &1["row"])
  end

  @bson_run_by %{
    "encode" => "every encode row writes exactly its bytes",
    "size" => "every size row writes a document of its length",
    "decode" => "every decode row reads its document",
    "reject" => "every reject row is refused as a protocol error",
    "encode_refuse" => "the encoder refuses the NUL key before it writes a byte",
    "datetime_floor" => "every datetime floor row floors to its millis and reads back"
  }

  @trust_run_by %{
    "canonical" => "CanonicalAddresses",
    "parse" => "FileTextLoads",
    "lookup" => "LookupsMatchTheRecordedKey",
    "safety" => "PathSafetyRefusals",
    "save" => "SavesRewriteTheFile"
  }

  defp disposition(held, %Row{file: "bson-vectors/v1.json", data: data} = row, _intents) do
    run(held, row, bson_test(data["kind"], row))
  end

  defp disposition(held, %Row{file: "driver-vectors/consume-constants.json"} = row, _intents) do
    run(held, row, "ConsumeConstantsMatchConsumeConstantsFile")
  end

  defp disposition(held, %Row{file: "driver-vectors/server-limits.json"} = row, _intents) do
    run(held, row, "ServerLimitsMatchServerLimitsFile")
  end

  defp disposition(held, %Row{file: "driver-vectors/ring-constants.json"} = row, _intents) do
    run(held, row, "ConstantsMatchRingConstants")
  end

  defp disposition(
         held,
         %Row{file: "driver-vectors/ring-inputs.json", data: data} = row,
         _intents
       ) do
    if data["intent"] do
      run(held, row, "every intent is refused with its message")
    else
      run(held, row, ring_input_test(data, row))
    end
  end

  defp disposition(held, %Row{file: "driver-vectors/ring-routing.json"} = row, _intents) do
    if String.starts_with?(row.name, "placement/") do
      run(held, row, "EveryPlacementLandsInTheServersSlot")
    else
      run(held, row, "EveryPlanRowMakesTheServersFrames")
    end
  end

  defp disposition(held, %Row{file: "driver-vectors/scram-argon2id.json"} = row, _intents) do
    hold(held, row, "scram-e14")
  end

  defp disposition(held, %Row{file: "driver-vectors/v1.json", data: data} = row, intents) do
    v1_disposition(held, row, data, intents)
  end

  defp disposition(held, %Row{file: "trust-vectors/v1.json", data: data} = row, _intents) do
    case Map.fetch(@trust_run_by, data["group"]) do
      {:ok, test} ->
        run(held, row, test)

      :error ->
        raise ArgumentError,
              "The trust row #{inspect(row.name)} names group #{inspect(data["group"])}, which " <>
                "the catalogue has no test for. Fix: map it in @trust_run_by, or hold the row."
    end
  end

  defp disposition(held, %Row{file: "uri-vectors/v1.json"} = row, _intents) do
    hold(held, row, "uri-phase-2")
  end

  defp v1_disposition(held, row, data, intents) do
    cond do
      data["kind"] == "frame" ->
        run(held, row, "FrameRowsMatchTheCorpus")

      data["group"] == "decode" and get_in(data, ["expect", "result"]) == "error" ->
        run(held, row, "every decoded error frame is the error the row names")

      data["group"] == "decode" ->
        hold(held, row, "auth-fail-phase-1b")

      data["group"] == "trust" and Map.has_key?(data, "known_servers") ->
        run(held, row, "every known_servers row of v1.json is parsed as the corpus says")

      data["group"] == "trust" ->
        hold(held, row, "certificate-fingerprint")

      data["group"] in ["auth", "session"] ->
        hold(held, row, "login-phase-1b")

      data["group"] == "ring" and data["kind"] == "exchange" ->
        run(held, row, "every ring exchange row decodes and maps its code")

      data["group"] == "ring" and data["kind"] == "refuse" ->
        refused_ring_disposition(held, row, data, intents)

      true ->
        raise ArgumentError,
              "The row #{inspect(row.name)} of driver-vectors/v1.json is in group " <>
                "#{inspect(data["group"])} with kind #{inspect(data["kind"])}, which the " <>
                "catalogue has no rule for. Fix: decide about the row here: the test that " <>
                "runs it, or the held rule and why."
    end
  end

  defp refused_ring_disposition(held, row, data, intents) do
    direction = data["refuse"]["direction"]

    cond do
      MapSet.member?(intents, row.name) ->
        run(held, row, "every intent is refused with its message")

      direction == "request" ->
        case data["request"]["opcode"] do
          222 -> hold(held, row, "no-request-codec")
          154 -> hold(held, row, "not-a-ring-request")
          _opcode -> hold(held, row, "server-canonical")
        end

      row.name in @topology_reply_rows ->
        hold(held, row, "topology-reply")

      row.name in @reply_semantics_rows ->
        hold(held, row, "reply-semantics")

      true ->
        run(held, row, "every refused reply and error is refused")
    end
  end

  defp bson_test(kind, row) do
    case Map.fetch(@bson_run_by, kind) do
      {:ok, test} ->
        test

      :error ->
        raise ArgumentError,
              "The BSON row #{inspect(row.name)} is of kind #{inspect(kind)}, which the " <>
                "catalogue has no test for. Fix: map the kind in @bson_run_by, or hold the row."
    end
  end

  defp ring_input_test(data, row) do
    opcode = data["opcode"]
    class = class_of(data["input"])

    cond do
      opcode in [218, 219, 221] ->
        "every RING_LIST, RING_COUNT and RING_ADMIN row encodes to its payload"

      opcode == 220 and class in 1..5 ->
        "every keyed write row encodes to its payload"

      opcode in [220, 224, 225] ->
        "every keyed read, lease, batch and get-many row encodes"

      true ->
        raise ArgumentError,
              "The ring-inputs row #{inspect(row.name)} names opcode #{inspect(opcode)} with " <>
                "class #{inspect(class)}, which the catalogue has no test for. Fix: add the " <>
                "opcode here with its step, or hold the row by a rule."
    end
  end

  defp class_of(input) when is_map(input) do
    case Map.get(input, "write") || Map.get(input, "read") do
      %{"class" => class} -> class
      _form -> nil
    end
  end

  defp class_of(_input), do: nil

  defp run(held, row, test), do: Held.run(held, row.key, test)
  defp hold(held, row, rule), do: Held.hold(held, row.key, Held.rule(held, rule))

  defp rows_of("bson-vectors/v1.json" = file) do
    document = Testdata.load(file)

    for vector <- field(document, "vectors", file) do
      row(file, field(vector, "name", file), vector)
    end
  end

  defp rows_of("driver-vectors/consume-constants.json" = file), do: scalar_constant_rows(file)
  defp rows_of("driver-vectors/server-limits.json" = file), do: scalar_constant_rows(file)

  defp rows_of("driver-vectors/ring-constants.json" = file) do
    document = Testdata.load(file)

    named =
      for section <- @ring_constant_sections,
          entry <- field(document, section, file) do
        row(file, "#{section}/#{field(entry, "name", file)}")
      end

    trailer =
      for {name, value} <- document |> field("trailer", file) |> Enum.sort(),
          trailer_name <- trailer_names(name, value, file) do
        row(file, "trailer/#{trailer_name}")
      end

    words =
      for {group, _entries} <- document |> field("words", file) |> Enum.sort() do
        row(file, "words/#{group}")
      end

    value_rules =
      for {name, _rule} <- document |> field("value_rules", file) |> Enum.sort() do
        row(file, "value_rules/#{name}")
      end

    type_words =
      for {group, _words} <- document |> field("type_words", file) |> Enum.sort() do
        row(file, "type_words/#{group}")
      end

    named ++ trailer ++ words ++ value_rules ++ type_words
  end

  defp rows_of("driver-vectors/ring-inputs.json" = file) do
    document = Testdata.load(file)

    rows =
      for entry <- field(document, "rows", file) do
        row(file, field(entry, "row", file), entry)
      end

    intents =
      for entry <- field(document, "intents", file) do
        row(file, field(entry, "row", file), %{"intent" => entry})
      end

    rows ++ intents
  end

  defp rows_of("driver-vectors/ring-routing.json" = file) do
    document = Testdata.load(file)

    placements =
      for placement <- field(document, "placements", file) do
        row(
          file,
          "placement/#{field(placement, "database", file)}/" <>
            "#{field(placement, "bucket", file)}/#{field(placement, "id", file)}",
          placement
        )
      end

    plans =
      for plan <- field(document, "plans", file) do
        row(file, "plan/#{field(plan, "name", file)}", plan)
      end

    placements ++ plans
  end

  defp rows_of("driver-vectors/scram-argon2id.json" = file) do
    document = Testdata.load(file)

    exchanges =
      for exchange <- field(document, "exchanges", file) do
        row(file, "exchange/#{field(exchange, "name", file)}")
      end

    windows =
      for window <- field(document, "window", file) do
        row(file, "window/#{field(window, "name", file)}")
      end

    [row(file, "rfc7677")] ++ exchanges ++ windows
  end

  defp rows_of("driver-vectors/v1.json" = file) do
    document = Testdata.load(file)

    for vector <- field(document, "vectors", file) do
      row(file, field(vector, "name", file), vector)
    end
  end

  defp rows_of("trust-vectors/v1.json" = file) do
    document = Testdata.load(file)

    for vector <- field(document, "vectors", file) do
      row(file, field(vector, "name", file), vector)
    end
  end

  defp rows_of("uri-vectors/v1.json" = file) do
    document = Testdata.load(file)

    accepted =
      for entry <- field(document, "cases", file) do
        row(file, "case/#{field(entry, "name", file)}")
      end

    refused =
      for entry <- field(document, "invalid", file) do
        row(file, "invalid/#{field(entry, "name", file)}")
      end

    accepted ++ refused
  end

  defp rows_of(file) do
    raise ArgumentError,
          "Vector file #{inspect(file)} has no row enumeration. Fix: add a rows_of/1 clause " <>
            "to Hoarddb.Conformance.Corpus that lists every row of the file, or hold the " <>
            "file's rows by a rule."
  end

  # The scalar constant files are one row per top-level constant, beside the two
  # members every vector file carries about itself.
  defp scalar_constant_rows(file) do
    file
    |> Testdata.load()
    |> Enum.reject(fn {name, _value} -> name in ["format", "license"] end)
    |> Enum.sort()
    |> Enum.map(fn {name, _value} -> row(file, name) end)
  end

  defp trailer_names(name, modes, file) when is_list(modes) do
    Enum.map(modes, &"#{name}/#{field(&1, "name", file)}")
  end

  defp trailer_names(name, _single_value, _file), do: [name]

  defp row(file, name, data \\ nil) do
    %Row{key: "#{file}:#{name}", file: file, name: name, data: data}
  end

  defp field(document, key, file) do
    case Map.fetch(document, key) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError,
              "Vector file #{inspect(file)} has no #{inspect(key)} member. Fix: check the " <>
                "file under clients/testdata against the row enumeration in " <>
                "Hoarddb.Conformance.Corpus."
    end
  end
end
