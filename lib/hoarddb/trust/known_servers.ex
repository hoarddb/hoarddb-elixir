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

defmodule Hoarddb.Trust.KnownServers do
  @moduledoc """
  The `known_servers` trust store: the server public keys this machine has
  consented to, by canonical `host:port`.

  The rules are pinned as data in `clients/testdata/trust-vectors/v1.json`:

    * every host is looked up and recorded in one canonical form
      (`canonical_address/1`);
    * lines end at LF, one trailing CR is stripped, and only runs of space and
      tab separate fields (`parse_text/2`);
    * the file and its directory must belong to the user or root and must not be
      group- or world-writable, and the file must not be a link
      (`check_trust_path/1`);
    * a first-seen server is appended under a lock after re-reading the file
      (`trust/3`), and a key is replaced through a temporary file and a rename
      (`replace/3`).

  The rules are pure functions of the file text and of the facts about a path, so
  the corpus pins them without a filesystem. `open/1`, `trust/3` and `replace/3`
  are the wiring: they collect the facts and move the bytes. Ownership is read
  from `/proc/self/status`, which Linux provides and other systems do not; where
  it cannot be read the store refuses, naming the pin to use instead, because a
  check that cannot run is not a check.
  """

  alias Hoarddb.Trust.Fingerprint

  defmodule Lookup do
    @moduledoc "The outcome of a lookup: what is recorded, and the two fingerprints a refusal names."

    @enforce_keys [:match, :presented_fingerprint]
    defstruct [:match, :presented_fingerprint, :recorded_fingerprint]

    @type match :: :known | :unknown | :changed
    @type t :: %__MODULE__{
            match: match(),
            presented_fingerprint: String.t(),
            recorded_fingerprint: String.t() | nil
          }
  end

  defmodule PathFacts do
    @moduledoc "What a trust path is, as the safety rules judge it."

    @enforce_keys [:path, :directory?, :symlink?, :kind, :mode, :owner_uid, :current_uid]
    defstruct [:path, :directory?, :symlink?, :kind, :mode, :owner_uid, :current_uid]

    @type kind :: :regular | :directory | :other

    @type t :: %__MODULE__{
            path: String.t(),
            directory?: boolean(),
            symlink?: boolean(),
            kind: kind(),
            mode: non_neg_integer(),
            owner_uid: non_neg_integer(),
            current_uid: non_neg_integer()
          }
  end

  @default_port 7433
  @public_key_size 32
  @hex_digits @public_key_size * 2
  @lock_wait_milliseconds 5_000
  @lock_retry_milliseconds 10

  @enforce_keys [:path]
  defstruct [:path, entries: %{}]

  @type t :: %__MODULE__{path: String.t(), entries: %{optional(String.t()) => String.t()}}

  @doc "The port an address without one means, written out by the canonical form."
  @spec default_port() :: pos_integer()
  def default_port, do: @default_port

  @doc """
  The one form of a server address the store records and looks up: a name
  lowercased with one trailing dot stripped, an IPv4 address in dotted decimal,
  an IPv6 address in its compressed form in brackets, and the port always written
  out (7433 when the address has none) without leading zeros.

  No name is resolved, so `127.0.0.1` and `localhost` stay different names.
  """
  @spec canonical_address(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def canonical_address(address) when is_binary(address) do
    with {:ok, {host, port_text}} <- split_address(address),
         {:ok, port} <- canonical_port(address, port_text),
         {:ok, host} <- canonical_host(address, host) do
      {:ok, host <> ":" <> port}
    end
  end

  @doc """
  The entries the file text `file_text` loads to: each canonical `host:port` with
  the lowercase hex of its key.

  A malformed line is skipped, never rejected: a host that does not canonicalise
  or a key that is not 64 hex digits makes that line absent from the entries, and
  every other line still loads.
  """
  @spec parse_text(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_text(file_text, source) when is_binary(file_text) and is_binary(source) do
    loaded =
      file_text
      |> lines()
      |> Enum.with_index(1)
      |> Enum.reduce_while({:ok, %{}, %{}}, fn {raw, number}, {:ok, entries, first_line} ->
        case parse_line(raw) do
          :skip ->
            {:cont, {:ok, entries, first_line}}

          {host, key} ->
            case Map.fetch(entries, host) do
              :error ->
                {:cont, {:ok, Map.put(entries, host, key), Map.put(first_line, host, number)}}

              {:ok, ^key} ->
                {:cont, {:ok, entries, first_line}}

              {:ok, earlier} ->
                {:halt,
                 {:error,
                  duplicate_refusal(
                    source,
                    host,
                    Map.fetch!(first_line, host),
                    earlier,
                    number,
                    key
                  )}}
            end
        end
      end)

    case loaded do
      {:ok, entries, _first_line} -> {:ok, entries}
      {:error, message} -> {:error, message}
    end
  end

  @doc "The store the file text `file_text` loads to, without touching the filesystem."
  @spec from_text(String.t() | nil, String.t()) :: {:ok, t()} | {:error, String.t()}
  def from_text(file_text, source) when is_binary(source) do
    case parse_text(file_text || "", source) do
      {:ok, entries} -> {:ok, %__MODULE__{path: source, entries: entries}}
      {:error, message} -> {:error, message}
    end
  end

  @doc """
  What the store knows about `host` and the key it presented.

  A key other than the recorded one is `:changed`, never a first sight, and the
  lookup names both fingerprints so a refusal can name both too.
  """
  @spec lookup(t(), String.t(), binary()) :: {:ok, Lookup.t()} | {:error, String.t()}
  def lookup(%__MODULE__{entries: entries}, host, public_key) do
    with {:ok, canonical} <- canonical_address(host),
         {:ok, key_hex} <- key_hex(public_key) do
      presented = Fingerprint.of(public_key)

      case Map.fetch(entries, canonical) do
        :error ->
          {:ok,
           %Lookup{match: :unknown, presented_fingerprint: presented, recorded_fingerprint: nil}}

        {:ok, ^key_hex} ->
          {:ok,
           %Lookup{
             match: :known,
             presented_fingerprint: presented,
             recorded_fingerprint: presented
           }}

        {:ok, recorded} ->
          {:ok,
           %Lookup{
             match: :changed,
             presented_fingerprint: presented,
             recorded_fingerprint: fingerprint_of_hex(recorded)
           }}
      end
    end
  end

  @doc """
  Applies the safety rules to the facts about a trust path.

  A path is refused when a file is a symbolic link or not a regular file, when the
  directory is not a directory, when either is owned by neither the user nor root,
  or when either is writable by its group or by other users. The refusal names the
  command that fixes it.
  """
  @spec check_trust_path(PathFacts.t()) :: :ok | {:error, String.t()}
  def check_trust_path(%PathFacts{} = facts) do
    cond do
      not facts.directory? and facts.symlink? ->
        {:error,
         "The known_servers file #{inspect(facts.path)} is a symbolic link, and hoardDB does " <>
           "not read or write the trust store through a link: a save would write to the link's " <>
           "target. Fix: replace the link with a copy of the file it points to: " <>
           "cp \"$(readlink -f #{facts.path})\" #{facts.path}.new && mv #{facts.path}.new #{facts.path}"}

      not facts.directory? and facts.kind != :regular ->
        {:error,
         "The known_servers file #{inspect(facts.path)} is not a regular file. " <>
           "Fix: move it aside and connect again: mv #{facts.path} #{facts.path}.bak"}

      facts.directory? and facts.kind != :directory ->
        {:error,
         "The directory holding known_servers, #{inspect(facts.path)}, is not a directory. " <>
           "Fix: move it aside and connect again: mv #{facts.path} #{facts.path}.bak"}

      true ->
        check_permissions(facts)
    end
  end

  @doc """
  Applies a save to the file text and returns the whole text afterwards.

  `:append` records a first-seen server (and writes nothing when the host is
  already recorded with the same key); `:replace` accepts a new key, rewriting the
  host's first line and dropping its later ones while every other line stays
  verbatim.
  """
  @spec save_text(String.t() | nil, :append | :replace, String.t(), binary(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def save_text(file_text, action, host, public_key, source)
      when is_binary(source) and (is_binary(file_text) or is_nil(file_text)) do
    text = file_text || ""

    with {:ok, canonical} <- canonical_address(host),
         {:ok, key_hex} <- key_hex(public_key),
         {:ok, recorded} <- parse_text(text, source) do
      case action do
        :append -> append_text(text, canonical, key_hex, recorded, source)
        :replace -> replace_text(text, canonical, key_hex)
        other -> {:error, unknown_action_refusal(other)}
      end
    end
  end

  @doc "Opens the store backed by the file at `path`. A missing file is an empty store."
  @spec open(String.t()) :: {:ok, t()} | {:error, String.t()}
  def open(path) when is_binary(path) do
    with :ok <- check_directory(path),
         {:ok, text} <- read_store_text(path) do
      case parse_text(text, path) do
        {:ok, entries} -> {:ok, %__MODULE__{path: path, entries: entries}}
        {:error, message} -> {:error, message}
      end
    end
  end

  @doc """
  Records a first-seen server: under the file lock the file is re-read, and one
  line is appended unless the host is already recorded. A key another process
  recorded for the host meanwhile is compared first, and a different one is
  refused, never written as a second line.
  """
  @spec trust(t(), String.t(), binary()) :: {:ok, t()} | {:error, String.t()}
  def trust(%__MODULE__{path: path}, host, public_key) do
    with :ok <- ensure_store_directory(path),
         {:ok, lock} <- acquire_lock(path) do
      try do
        with {:ok, current} <- read_store_text(path),
             {:ok, updated} <- save_text(current, :append, host, public_key, path),
             :ok <- append_suffix(path, current, updated) do
          reload(path, updated)
        end
      after
        release_lock(lock)
      end
    end
  end

  @doc """
  Records `public_key` as the key for `host` in place of any recorded one: the
  explicit "accept the new key" action. Under the file lock the file is re-read,
  and a new file is written through a temporary file and a rename, keeping every
  other line verbatim.
  """
  @spec replace(t(), String.t(), binary()) :: {:ok, t()} | {:error, String.t()}
  def replace(%__MODULE__{path: path}, host, public_key) do
    with :ok <- ensure_store_directory(path),
         {:ok, lock} <- acquire_lock(path) do
      try do
        with {:ok, current} <- read_store_text(path),
             {:ok, updated} <- save_text(current, :replace, host, public_key, path),
             :ok <- write_file_atomically(path, updated) do
          reload(path, updated)
        end
      after
        release_lock(lock)
      end
    end
  end

  # ---- the canonical host form ---------------------------------------------

  defp split_address("") do
    {:error,
     "The server address is empty. Fix: write it as host:port, for example " <>
       "db.internal:#{@default_port}."}
  end

  defp split_address("[" <> rest = address) do
    case :binary.split(rest, "]") do
      [_without_bracket] ->
        {:error,
         "Server address #{inspect(address)} opens a bracket but never closes it. " <>
           "Fix: write an IPv6 address as [::1]:#{@default_port}."}

      [bracketed, after_bracket] ->
        host = "[" <> bracketed <> "]"

        case after_bracket do
          "" ->
            {:ok, {host, ""}}

          ":" ->
            {:error,
             "Server address #{inspect(address)} ends with ':' but has no port. " <>
               "Fix: write [address]:port, for example [::1]:#{@default_port}, or leave out " <>
               "the ':' for the default port."}

          ":" <> port ->
            {:ok, {host, port}}

          _other ->
            {:error,
             "Server address #{inspect(address)} has #{inspect(after_bracket)} after the " <>
               "bracketed address. Fix: write it as [address]:port."}
        end
    end
  end

  defp split_address(address) do
    case :binary.matches(address, ":") do
      [] ->
        {:ok, {address, ""}}

      [_one] ->
        case :binary.split(address, ":") do
          [_host, ""] ->
            {:error,
             "Server address #{inspect(address)} ends with ':' but has no port. " <>
               "Fix: write host:port, for example db.internal:#{@default_port}."}

          [host, port] ->
            {:ok, {host, port}}
        end

      _more ->
        {:error,
         "Server address #{inspect(address)} has more than one ':'. Fix: an IPv6 address " <>
           "must be written in brackets, for example [::1]:#{@default_port}."}
    end
  end

  defp canonical_port(_address, "") do
    {:ok, Integer.to_string(@default_port)}
  end

  defp canonical_port(address, port_text) do
    refusal =
      "The port of server address #{inspect(address)} is #{inspect(port_text)}, which is not " <>
        "a number from 1 to 65535 (at most five digits). Fix: write a port from 1 to 65535, " <>
        "or leave it out for the default port #{@default_port}."

    with true <- byte_size(port_text) <= 5,
         true <- digits?(port_text),
         {port, ""} <- Integer.parse(port_text),
         true <- port in 1..65_535 do
      {:ok, Integer.to_string(port)}
    else
      _other -> {:error, refusal}
    end
  end

  defp canonical_host(address, "[" <> _ = bracketed) do
    literal = binary_part(bracketed, 1, byte_size(bracketed) - 2)

    {literal, zone} =
      case :binary.split(literal, "%") do
        [literal] -> {literal, ""}
        [literal, zone] -> {literal, zone}
      end

    cond do
      zone != "" and not host_name_text?(zone) ->
        {:error,
         "Server address #{inspect(address)} has the zone #{inspect(zone)}. " <>
           "Fix: a zone may only hold ASCII letters, digits, '-', '_' and '.'."}

      true ->
        case parse_ipv6(literal) do
          {:ok, groups} ->
            {:ok, "[" <> format_ipv6(groups) <> if(zone == "", do: "", else: "%" <> zone) <> "]"}

          :error ->
            {:error,
             "Server address #{inspect(address)} holds #{inspect(literal)} in brackets, " <>
               "which is not an IPv6 address. Fix: brackets are for IPv6 only (write an IPv4 " <>
               "address as 127.0.0.1:#{@default_port})."}
        end
    end
  end

  defp canonical_host(address, "") do
    {:error,
     "Server address #{inspect(address)} has no host. Fix: write host:port, for example " <>
       "db.internal:#{@default_port}."}
  end

  defp canonical_host(address, host) do
    cond do
      digits_and_dots?(host) ->
        canonical_ipv4(address, host)

      # The character check runs on the host as written, before any case folding:
      # Unicode lower-casing maps U+0130 to "i" and U+212A (Kelvin) to "k", which
      # would make a non-ASCII name canonicalise to an ASCII one.
      not host_name_text?(host) ->
        {:error,
         "Server address #{inspect(address)} has the host #{inspect(host)}. " <>
           "Fix: a host name may only hold ASCII letters, digits, '-', '_' and '.'."}

      true ->
        name = host |> strip_trailing_dot() |> ascii_downcase()

        if Enum.any?(String.split(name, "."), &(&1 == "")) do
          {:error,
           "Server address #{inspect(address)} has the host #{inspect(host)}, which has an " <>
             "empty label (two dots together, or a leading dot). Fix: write the name without " <>
             "an empty label, such as db.internal:#{@default_port}."}
        else
          {:ok, name}
        end
    end
  end

  defp canonical_ipv4(address, host) do
    refusal =
      "Server address #{inspect(address)} has the host #{inspect(host)}, which is made of " <>
        "digits and dots but is not an IPv4 address. Fix: write four numbers from 0 to 255 " <>
        "without leading zeros, like 127.0.0.1."

    parts = String.split(host, ".")

    with true <- length(parts) == 4,
         true <- Enum.all?(parts, &ipv4_part?/1) do
      {:ok, Enum.map_join(parts, ".", &Integer.to_string(String.to_integer(&1)))}
    else
      _other -> {:error, refusal}
    end
  end

  defp ipv4_part?(part) do
    part != "" and byte_size(part) <= 3 and digits?(part) and
      (byte_size(part) == 1 or :binary.at(part, 0) != ?0) and
      String.to_integer(part) <= 255
  end

  defp parse_ipv6(literal) do
    case :inet.parse_address(String.to_charlist(literal)) do
      {:ok, groups} when tuple_size(groups) == 8 -> {:ok, groups}
      _other -> :error
    end
  end

  # RFC 5952: lowercase hex, the longest run of two or more zero groups as "::"
  # (the leftmost run on a tie), no compression of a single group, and a dotted
  # quad for an IPv4-mapped address.
  defp format_ipv6({0, 0, 0, 0, 0, 0xFFFF, high, low}) do
    "::ffff:" <>
      Enum.join(
        [
          Bitwise.bsr(high, 8),
          Bitwise.band(high, 0xFF),
          Bitwise.bsr(low, 8),
          Bitwise.band(low, 0xFF)
        ],
        "."
      )
  end

  defp format_ipv6(groups) do
    groups = Tuple.to_list(groups)

    case longest_zero_run(groups) do
      nil ->
        Enum.map_join(groups, ":", &hex_group/1)

      {start, length} ->
        left = groups |> Enum.take(start) |> Enum.map_join(":", &hex_group/1)

        right =
          groups |> Enum.drop(start + length) |> Enum.map_join(":", &hex_group/1)

        left <> "::" <> right
    end
  end

  defp hex_group(group), do: Integer.to_string(group, 16) |> ascii_downcase()

  defp longest_zero_run(groups) do
    groups
    |> Enum.with_index()
    |> Enum.reduce({nil, 0, nil, 0}, fn {group, index},
                                        {best_start, best_length, run_start, run_length} ->
      if group == 0 do
        start = if run_start == nil, do: index, else: run_start
        length = run_length + 1

        if length > best_length do
          {start, length, start, length}
        else
          {best_start, best_length, start, length}
        end
      else
        {best_start, best_length, nil, 0}
      end
    end)
    |> then(fn {best_start, best_length, _run_start, _run_length} ->
      if best_length >= 2, do: {best_start, best_length}, else: nil
    end)
  end

  # ---- the line grammar ----------------------------------------------------

  # Lines end at LF only: a last line without LF is still a line, one trailing LF
  # is not a line of its own, and no other character separates lines.
  defp lines(""), do: []

  defp lines(text) do
    body =
      if String.ends_with?(text, "\n"), do: binary_part(text, 0, byte_size(text) - 1), else: text

    :binary.split(body, "\n", [:global])
  end

  # Only space and tab separate fields, and only one trailing CR is stripped: any
  # other character, a Unicode separator included, is part of a field, so a line
  # that holds one where a separator belongs is malformed.
  defp parse_line(raw) do
    body = if String.ends_with?(raw, "\r"), do: binary_part(raw, 0, byte_size(raw) - 1), else: raw

    case body do
      "" -> :skip
      "#" <> _comment -> :skip
      line -> parse_fields(line)
    end
  end

  defp parse_fields(line) do
    with [host_text, key_text | _rest] <- String.split(line, [" ", "\t"], trim: true),
         true <- byte_size(key_text) == @hex_digits,
         true <- hex?(key_text),
         {:ok, canonical} <- canonical_address(host_text) do
      {canonical, ascii_downcase(key_text)}
    else
      _malformed -> :skip
    end
  end

  defp duplicate_refusal(source, host, first_number, earlier, number, key) do
    "#{source} records two different keys for #{host} (line #{first_number}: " <>
      "#{fingerprint_of_hex(earlier)}, line #{number}: #{fingerprint_of_hex(key)}). " <>
      "Fix: delete the line for the key you do not trust from #{source}, then connect again."
  end

  # The file records the key itself, as lowercase hex: not its fingerprint, which
  # is a hash and could never be compared with a key a server presents.
  defp key_hex(public_key) when is_binary(public_key) do
    case byte_size(public_key) do
      @public_key_size ->
        {:ok, Base.encode16(public_key, case: :lower)}

      size ->
        {:error,
         "An ed25519 public key is #{Fingerprint.public_key_size()} bytes; this one is #{size}. " <>
           "Fix: pass the raw key bytes (the last #{Fingerprint.public_key_size()} bytes of the " <>
           "key's SubjectPublicKeyInfo), not the certificate's DER."}
    end
  end

  # A recorded entry holds the key; a refusal names fingerprints, so the key is
  # hashed first.
  defp fingerprint_of_hex(key_hex) do
    key_hex |> Base.decode16!(case: :lower) |> Fingerprint.of()
  end

  # ---- saving ---------------------------------------------------------------

  defp append_text(text, canonical, key_hex, recorded, source) do
    case Map.fetch(recorded, canonical) do
      {:ok, ^key_hex} ->
        {:ok, text}

      {:ok, existing} ->
        {:error,
         "WARNING: the server key for #{canonical} has changed! recorded fingerprint: " <>
           "#{fingerprint_of_hex(existing)}, presented fingerprint: #{fingerprint_of_hex(key_hex)}. " <>
           "This could indicate a man-in-the-middle attack. Fix: if you replaced the server on " <>
           "purpose, accept the new key; otherwise delete the line for #{canonical} from " <>
           "#{source} and connect again."}

      :error ->
        line = "#{canonical} #{key_hex}\n"

        if text != "" and not String.ends_with?(text, "\n") do
          {:ok, text <> "\n" <> line}
        else
          {:ok, text <> line}
        end
    end
  end

  defp replace_text(text, canonical, key_hex) do
    replacement = "#{canonical} #{key_hex}\n"

    {rewritten, replaced?} =
      text
      |> lines()
      |> Enum.reduce({[], false}, fn raw, {acc, replaced?} ->
        case parse_line(raw) do
          {^canonical, _recorded} ->
            if replaced?, do: {acc, true}, else: {[replacement | acc], true}

          _other ->
            {[raw <> "\n" | acc], replaced?}
        end
      end)

    rewritten = rewritten |> Enum.reverse() |> Enum.join()

    if replaced?, do: {:ok, rewritten}, else: {:ok, rewritten <> replacement}
  end

  defp unknown_action_refusal(action) do
    "The save action #{inspect(action)} is not one this driver knows. " <>
      "Fix: pass :append to record a first-seen server, or :replace to accept a new key."
  end

  # ---- the wiring: read, check, lock, write ---------------------------------

  defp read_store_text(path) do
    with {:ok, current_uid} <- current_uid() do
      case File.lstat(path) do
        {:error, :enoent} ->
          {:ok, ""}

        {:ok, stat} ->
          facts = facts_of(path, stat, false, current_uid)

          with :ok <- check_trust_path(facts) do
            case File.read(path) do
              {:ok, text} ->
                {:ok, text}

              {:error, reason} ->
                {:error,
                 "Could not read the known_servers file #{inspect(path)}: #{format_reason(reason)}. " <>
                   "Fix: check that you can read it (mode 0600 is the usual one), then connect again."}
            end
          end

        {:error, reason} ->
          {:error,
           "Could not look at the known_servers file #{inspect(path)}: #{format_reason(reason)}. " <>
             "Fix: check that its directory exists and that you can reach it."}
      end
    end
  end

  defp check_directory(path) do
    directory = Path.dirname(Path.expand(path))

    with {:ok, current_uid} <- current_uid() do
      case File.stat(directory) do
        # A missing directory means a missing store; the save path creates it.
        {:error, :enoent} ->
          :ok

        {:ok, stat} ->
          facts = facts_of(directory, stat, true, current_uid)
          check_trust_path(facts)

        {:error, reason} ->
          {:error,
           "Could not look at the directory holding known_servers, #{inspect(directory)}: " <>
             "#{format_reason(reason)}. Fix: check that you can reach it."}
      end
    end
  end

  # A directory reached through a symbolic link is accepted, and the checks apply
  # to the directory it resolves to: File.stat/1 follows the links.
  defp facts_of(path, stat, directory?, current_uid) do
    %PathFacts{
      path: path,
      directory?: directory?,
      symlink?: not directory? and stat.type == :symlink,
      kind: kind_of(stat.type),
      mode: Bitwise.band(stat.mode, 0o7777),
      owner_uid: stat.uid,
      current_uid: current_uid
    }
  end

  defp kind_of(:regular), do: :regular
  defp kind_of(:directory), do: :directory
  defp kind_of(_other), do: :other

  defp check_permissions(%PathFacts{} = facts) do
    what = if facts.directory?, do: "directory holding known_servers", else: "known_servers file"

    {problems, fixes} =
      {[], []}
      |> add_owner_problem(facts)
      |> add_mode_problem(facts)

    case problems do
      [] ->
        :ok

      _any ->
        {:error,
         "The #{what} #{inspect(facts.path)} #{Enum.join(problems, " and ")}, so another user " <>
           "could change which servers you trust. Fix: #{Enum.join(fixes, " && ")}"}
    end
  end

  defp add_owner_problem({problems, fixes}, facts) do
    if facts.owner_uid == facts.current_uid or facts.owner_uid == 0 do
      {problems, fixes}
    else
      {problems ++
         [
           "is owned by uid #{facts.owner_uid}, which is neither you (uid #{facts.current_uid}) " <>
             "nor root"
         ], fixes ++ ["chown #{facts.current_uid} #{facts.path}"]}
    end
  end

  defp add_mode_problem({problems, fixes}, facts) do
    writable_by_others =
      Bitwise.band(facts.mode, 0o020) != 0 or Bitwise.band(facts.mode, 0o002) != 0

    if writable_by_others do
      {problems ++
         [
           "is writable by its group or by other users (mode " <>
             (facts.mode |> Integer.to_string(8) |> String.pad_leading(4, "0")) <> ")"
         ], fixes ++ ["chmod #{if facts.directory?, do: "700", else: "600"} #{facts.path}"]}
    else
      {problems, fixes}
    end
  end

  defp ensure_store_directory(path) do
    directory = Path.dirname(Path.expand(path))

    if File.dir?(directory) do
      :ok
    else
      case File.mkdir_p(directory) do
        :ok ->
          case File.chmod(directory, 0o700) do
            :ok ->
              :ok

            {:error, reason} ->
              {:error,
               "Could not restrict the new directory #{inspect(directory)} to its owner: " <>
                 "#{format_reason(reason)}. Fix: chmod 700 #{directory}."}
          end

        {:error, reason} ->
          {:error,
           "Could not create the directory holding known_servers, #{inspect(directory)}: " <>
             "#{format_reason(reason)}. Fix: create it with mkdir -p #{directory} && chmod 700 #{directory}."}
      end
    end
  end

  # An exclusive create is the lock: a crashed process leaves the lock file
  # behind, which is why the refusal names it and how to remove it.
  defp acquire_lock(path) do
    lock_path = path <> ".lock"
    deadline = System.monotonic_time(:millisecond) + @lock_wait_milliseconds
    try_lock(lock_path, deadline)
  end

  defp try_lock(lock_path, deadline) do
    case :file.open(lock_path, [:write, :exclusive, :raw]) do
      {:ok, device} ->
        :ok = :file.close(device)
        {:ok, lock_path}

      {:error, :eexist} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error,
           "Another process has held the lock on #{lock_path} for more than " <>
             "#{div(@lock_wait_milliseconds, 1000)} seconds while saving known_servers. " <>
             "Fix: if no other hoardDB client is running, remove the stale lock with: rm #{lock_path}"}
        else
          Process.sleep(@lock_retry_milliseconds)
          try_lock(lock_path, deadline)
        end

      {:error, reason} ->
        {:error,
         "Could not create the lock #{lock_path}: #{format_reason(reason)}. " <>
           "Fix: check that its directory exists and that you can write to it."}
    end
  end

  defp release_lock(lock_path), do: File.rm(lock_path)

  defp append_suffix(path, current, updated) do
    suffix = binary_part(updated, byte_size(current), byte_size(updated) - byte_size(current))

    if suffix == "" do
      :ok
    else
      with :ok <- append_bytes(path, suffix),
           :ok <- restrict_new_file(path, current) do
        :ok
      end
    end
  end

  defp append_bytes(path, suffix) do
    case File.open(path, [:append, :binary]) do
      {:ok, device} ->
        result =
          try do
            with :ok <- IO.binwrite(device, suffix) do
              :file.sync(device)
            end
          after
            File.close(device)
          end

        case result do
          :ok ->
            :ok

          {:error, reason} ->
            {:error,
             "Could not append to the known_servers file #{inspect(path)}: #{format_reason(reason)}. " <>
               "Fix: check that you can write it, then connect again."}
        end

      {:error, reason} ->
        {:error,
         "Could not open the known_servers file #{inspect(path)} for appending: " <>
           "#{format_reason(reason)}. Fix: check that you can write it, then connect again."}
    end
  end

  # A new store is created 0600 whatever the umask.
  defp restrict_new_file(path, current) do
    if current == "" do
      case File.chmod(path, 0o600) do
        :ok ->
          :ok

        {:error, reason} ->
          {:error,
           "Could not set the new known_servers file #{inspect(path)} to mode 600: " <>
             "#{format_reason(reason)}. Fix: chmod 600 #{path}."}
      end
    else
      :ok
    end
  end

  defp write_file_atomically(path, text) do
    temporary = "#{path}.tmp-#{System.unique_integer([:positive])}"

    with :ok <- write_temporary(temporary, text),
         :ok <- rename_into_place(temporary, path) do
      :ok
    end
  end

  defp write_temporary(temporary, text) do
    case File.open(temporary, [:write, :binary, :exclusive]) do
      {:ok, device} ->
        result =
          try do
            with :ok <- IO.binwrite(device, text) do
              :file.sync(device)
            end
          after
            File.close(device)
          end

        case result do
          :ok ->
            case File.chmod(temporary, 0o600) do
              :ok ->
                :ok

              {:error, reason} ->
                File.rm(temporary)

                {:error,
                 "Could not set #{inspect(temporary)} to mode 600: #{format_reason(reason)}. " <>
                   "Fix: chmod 600 #{temporary}."}
            end

          {:error, reason} ->
            File.rm(temporary)

            {:error,
             "Could not write #{inspect(temporary)}: #{format_reason(reason)}. " <>
               "Fix: check that you can write its directory."}
        end

      {:error, reason} ->
        {:error,
         "Could not create #{inspect(temporary)}: #{format_reason(reason)}. " <>
           "Fix: check that you can write its directory."}
    end
  end

  defp rename_into_place(temporary, path) do
    case File.rename(temporary, path) do
      :ok ->
        :ok

      {:error, reason} ->
        File.rm(temporary)

        {:error,
         "Could not move #{inspect(temporary)} into place as #{inspect(path)}: " <>
           "#{format_reason(reason)}. Fix: check that its directory exists and that you can write it."}
    end
  end

  defp reload(path, text) do
    case parse_text(text, path) do
      {:ok, entries} -> {:ok, %__MODULE__{path: path, entries: entries}}
      {:error, message} -> {:error, message}
    end
  end

  # The effective uid decides what a write may do, so it is the second field of
  # `Uid:` in /proc/self/status (real, effective, saved, filesystem).
  defp current_uid do
    case File.read("/proc/self/status") do
      {:ok, status} ->
        case effective_uid(status) do
          nil -> uid_unavailable()
          uid -> {:ok, uid}
        end

      {:error, _reason} ->
        uid_unavailable()
    end
  end

  defp effective_uid(status) do
    status
    |> String.split("\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        ["Uid", fields] -> fields |> String.split() |> Enum.at(1) |> parse_uid()
        _other -> nil
      end
    end)
  end

  defp parse_uid(nil), do: nil

  defp parse_uid(field) do
    case Integer.parse(field) do
      {uid, ""} -> uid
      _other -> nil
    end
  end

  defp uid_unavailable do
    {:error,
     "This system does not report the owner of a file, so hoardDB cannot check who may change " <>
       "known_servers. Fix: pass the server's fingerprint pin (SHA256:<64 hex characters>) " <>
       "instead of a known_servers file."}
  end

  defp format_reason(reason) when is_atom(reason) do
    case :file.format_error(reason) do
      message when is_list(message) -> List.to_string(message)
      message when is_binary(message) -> message
    end
  end

  defp format_reason(reason), do: inspect(reason)

  defp digits?(binary) do
    binary != "" and for(<<character <- binary>>, do: character in ?0..?9) |> Enum.all?()
  end

  defp digits_and_dots?(binary) do
    binary != "" and
      for(<<character <- binary>>, do: character in ?0..?9 or character == ?.) |> Enum.all?()
  end

  defp host_name_text?(binary) do
    binary
    |> :binary.bin_to_list()
    |> Enum.all?(fn character ->
      character in ?a..?z or character in ?A..?Z or character in ?0..?9 or
        character in [?-, ?_, ?.]
    end)
  end

  defp strip_trailing_dot(binary) do
    if String.ends_with?(binary, "."),
      do: binary_part(binary, 0, byte_size(binary) - 1),
      else: binary
  end

  defp hex?(binary) do
    for(<<character <- binary>>, do: hex_digit?(character)) |> Enum.all?()
  end

  defp hex_digit?(character) do
    character in ?0..?9 or character in ?a..?f or character in ?A..?F
  end

  defp ascii_downcase(binary) do
    for <<character <- binary>>, into: <<>> do
      if character in ?A..?Z, do: <<character + 32>>, else: <<character>>
    end
  end
end
