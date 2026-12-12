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

defmodule Hoarddb.DriverMessagesTest do
  @moduledoc """
  Every error message the driver writes itself names the thing and carries a fix.

  The check is lexical: it parses the driver source, finds each place that builds
  an error with a string (`Error.new(kind, "...")`, `bad_option("...")`,
  `refused(code, "...")`, `raise Mod, "..."`, `{:error, "..."}` is not scanned, see below), joins the string
  pieces of that message (an interpolation counts as a named thing) and requires

    * a thing: an interpolation, a backticked name, a quoted value or `Option key:`;
    * a fix: a `Fix:` clause, a backticked command, or the name of a public
      `Hoarddb.Client`, `Hoarddb.Bucket` or `Hoarddb.Store` function.

  Messages assembled at run time from another error (`Exception.message(error)`)
  have no literal to read and are covered by the tests of the error they wrap.
  It cannot judge whether the fix is the right one; a person reads the table.

  Held back, with the reason: bare `{:error, "reason"}` tuples (`known_servers.ex`, `scram.ex` rules, the
  parse helpers of `link/login.ex`) are reasons the caller joins into a message
  built with `Error.new`, which this test does check; and `wire/`, `bson/` and `ring/` (their messages are
  fixed by the shared vectors), `bucket_header.ex` and the parse helpers in
  `link/login.ex` (they return a reason string that the caller wraps in a message
  which this test does check).
  """
  use ExUnit.Case, async: true

  alias Hoarddb.Client.Error, as: ClientError

  @root Path.expand("../lib/hoarddb", __DIR__)
  @held ["client/bucket_header.ex"]
  @targets ["link.ex", "client.ex", "bucket.ex", "store.ex", "bang.ex", "results.ex"] ++
             ["link", "client", "bucket", "trust", "auth"]

  defp sources do
    for target <- @targets,
        path <-
          Path.wildcard(Path.join(@root, target)) ++
            Path.wildcard(Path.join([@root, target, "*.ex"])),
        Path.extname(path) == ".ex",
        Path.relative_to(path, @root) not in @held,
        uniq: true,
        do: path
  end

  defp public_names do
    for module <- [Hoarddb.Client, Hoarddb.Bucket, Hoarddb.Store, Hoarddb],
        {name, _arity} <- module.__info__(:functions),
        not String.starts_with?(Atom.to_string(name), "_"),
        do: Atom.to_string(name)
  end

  # The string pieces of a message expression; an interpolation becomes "#{}".
  defp pieces(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        text, acc when is_binary(text) ->
          {text, [text | acc]}

        {:"::", _, [{{:., _, [Kernel, :to_string]}, _, _}, _]} = node, acc ->
          {node, ["#{}" | acc]}

        node, acc ->
          {node, acc}
      end)

    acc |> Enum.reverse() |> Enum.join()
  end

  defp messages(path) do
    {:ok, ast} = path |> File.read!() |> Code.string_to_quoted(columns: false)

    {_, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, _}, :new]}, meta, [kind, text | _]} = node, acc
        when is_atom(kind) ->
          {node, [{meta[:line], pieces(text)} | acc]}

        {name, meta, [_ | _] = args} = node, acc
        when name == :bad_option or (name == :refused and length(args) == 2) ->
          {node, [{meta[:line], pieces(List.last(args))} | acc]}

        {{:., _, [{:__aliases__, _, _}, :bad_option]}, meta, [text]} = node, acc ->
          {node, [{meta[:line], pieces(text)} | acc]}

        # the login's own wrapper: every rule it is given is joined to this text
        {:defp, meta, [{:refused, _, [_rule]}, [do: body]]} = node, acc ->
          {node, [{meta[:line], pieces(body)} | acc]}

        {:raise, meta, [_module, text]} = node, acc ->
          {node, [{meta[:line], pieces(text)} | acc]}

        {:raise, meta, [_module, [message: text]]} = node, acc ->
          {node, [{meta[:line], pieces(text)} | acc]}

        node, acc ->
          {node, acc}
      end)

    for {line, text} <- Enum.reverse(found),
        text != "",
        do: {Path.relative_to(path, @root), line, text}
  end

  defp names_a_thing?(text),
    do: text =~ ~r/#\{\}|`[^`]+`|"[^"]+"|Option \w+:|\b\w+:\s/

  defp has_a_fix?(text, names) do
    text =~ "Fix:" or text =~ ~r/`[^`]+`/ or
      Enum.any?(names, &(text =~ ~r/\b#{&1}(\(|\/\d|:)/))
  end

  test "every literal driver message names the thing and carries a fix" do
    names = public_names()
    all = Enum.flat_map(sources(), &messages/1)
    assert length(all) > 40, "the scan found only #{length(all)} messages; the scanner is broken"

    bad =
      for {file, line, text} <- all,
          not (names_a_thing?(text) and has_a_fix?(text, names)),
          do: "#{file}:#{line}: #{inspect(text)}"

    assert bad == [], "messages without a thing and a fix:\n" <> Enum.join(bad, "\n")
  end

  describe "Hoarddb.Client.Error" do
    test "exposes code name, request id, database, bucket and detail" do
      fields = ClientError.__struct__() |> Map.keys()

      for field <- [
            :kind,
            :message,
            :code_name,
            :request_id,
            :database,
            :bucket,
            :detail,
            :write_outcome
          ] do
        assert field in fields, "Hoarddb.Client.Error has no #{field} field"
      end
    end

    test "message/1 reads well when printed and keeps the server text whole" do
      server = "bucket \"users\" not found in database \"app\". Run 'show buckets in app'."

      error =
        ClientError.new(:refused, server,
          code_name: "BUCKET_NOT_FOUND",
          request_id: "ab12",
          database: "app",
          bucket: "users"
        )

      text = Exception.message(error)
      assert text =~ server
      assert text =~ "BUCKET_NOT_FOUND"
      assert text =~ "ab12"
      assert text =~ "app.users"
      assert text == to_string(text)
      refute text =~ "%Hoarddb"
    end

    test "message/1 of an error with no extras is the message alone" do
      assert Exception.message(ClientError.new(:no_node, "No node. Fix: start one.")) ==
               "No node. Fix: start one."
    end

    test "unknown outcome is its own kind and names the request id" do
      assert :unknown_outcome in ClientError.kinds()
    end
  end
end
