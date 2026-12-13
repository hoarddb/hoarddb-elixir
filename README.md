# hoardDB driver for Elixir

An Elixir client for the hoardDB ring: connect, log in, and read and write documents and the stores each document owns.

Licence: Apache-2.0. Needs Elixir 1.18.

## Install

Add the driver to the deps in your `mix.exs`:

```elixir
defp deps do
  [
    {:hoarddb, "~> 0.1"}
    # or, to track main, straight from git:
    # {:hoarddb, git: "https://github.com/hoarddb/hoarddb-elixir.git"}
  ]
end
```

```bash
mix deps.get
```

You need Elixir 1.18 and a C compiler: the one dependency, `argon2_elixir`, builds a small native library for the Argon2id password step. On Debian or Ubuntu: `sudo apt install build-essential erlang-dev`.

## Quickstart

Five steps from nothing to an insert and a get. You need `git`, `make` and Go for the server, and Elixir 1.18 for the driver.

1. Build and start a server (it needs no configuration file, listens on `127.0.0.1:7433` and creates the user `admin`):

   ```bash
   git clone https://github.com/hoarddb/hoarddb-server
   cd hoarddb-server
   make build
   export HOARDDB_ROOT_PASSWORD='<your password, at least 12 characters>'
   ./hoarddb-server >server.log 2>&1 &
   until grep -q 'listener listening' server.log; do sleep 1; done
   ```

2. Create a database and the bucket the examples use. A bucket declares its fields up front, and a field can be a store of any of the six types:

   ```bash
   printf '%s\n' \
     'create database app' \
     'use app' \
     'create bucket User { Name string, Age int, Purchases fifoStore, Photos lifoStore, Friends hashStore, Recipes btreeStore, Books heapStore, Data blobStore }' \
     | ./hoarddb -insecure -user admin
   ```

3. Read the server's key from its log. The driver trusts no key you did not name:

   ```bash
   export HOARDDB_FINGERPRINT=$(grep -o 'SHA256:[0-9a-f]*' server.log | head -1)
   ```

4. In a clone of the driver (the examples are not in the Hex package), fetch the dependencies and run the documents example:

   ```bash
   export HOARDDB_ADDRESS=127.0.0.1:7433 HOARDDB_USER=admin HOARDDB_PASSWORD="$HOARDDB_ROOT_PASSWORD"
   mix deps.get
   mix run examples/documents.exs
   ```

It prints:

```text
insert ada-1f3a9c2b: applied
get ada-1f3a9c2b: Name=Ada Age=36
update ada-1f3a9c2b: Age is now 37
...
```

The same in your own code:

```elixir
alias Hoarddb.Bson.Value

{:ok, client} =
  Hoarddb.connect(
    seeds: ["127.0.0.1:7433"],
    user: "admin",
    password: "<your password>",
    fingerprint: "SHA256:<64 hex>"
  )

users = Hoarddb.bucket(client, "app", "User")
{:ok, _} = Hoarddb.Bucket.insert(users, "ada", Name: Value.string("Ada"), Age: Value.int32(36))
{:ok, ada} = Hoarddb.Bucket.get(users, "ada")
{:ok, _} = Hoarddb.Bucket.push(users, "ada", "Purchases", Item: Value.string("coffee"))
```

Every verb takes the bucket first and options last, and answers `{:ok, result}` or `{:error, %Hoarddb.Client.Error{}}`. A read that finds nothing is `{:ok, nil}`, not an error.

## Connection options

`Hoarddb.connect/1` takes a keyword list. It dials nothing until the first request; a missing or mixed option fails at once, naming the option and the fix.

| Option | Meaning |
|---|---|
| `:seeds` | A list of `"host:port"` strings, any ring members. The port defaults to 7433. The driver learns the other members from them and sends each request to the member that owns the document. |
| `:user`, `:password` | The account. The driver derives the login key once and does not keep the password. |
| `:fingerprint`, `:fingerprints` | The key or keys the server may present, `SHA256:` and 64 hex characters. |
| `:known_servers` | The path of a file recording the key of each trusted node. |
| `:insecure` | `true` accepts any key. For a node you started yourself on this machine; it is loud about it. |
| `:dial_timeout`, `:request_timeout` | Milliseconds a connect with its login may take, and a call may wait for its answer. |
| `:eager_dial` | `true` connects and logs in before `start_link` returns, so a wrong address, key or password fails there. Default `false`: nothing is dialled until the first call. |

Trust is decided during the TLS handshake, before any password is sent, in this order: a pin (`:fingerprint` or `:fingerprints`) first; with no pin, the `:known_servers` file; with neither, `insecure: true`, which you must write out. A connection with none of the three is refused before anything is dialled. A pin mismatch is final: there is no prompt and no re-trust.

## Errors

Every error the driver returns on purpose is a `Hoarddb.Client.Error` (a connection that could not be made carries a `Hoarddb.Link.Error` in `cause`), and its message names the fix. Match on `kind`:

| Kind | Meaning |
|---|---|
| `:refused` | The server refused the request whole: a wrong field type, an id that exists, a verb the store does not take. `code_name` and `detail` carry what it said, and the message is its text. |
| `:schema_not_current` | The bucket's declaration changed under the call twice in a row. Nothing was written; repeat the call. |
| `:timeout` | No answer came within the request timeout. A write may or may not have been applied. |
| `:unknown_outcome` | A write was sent and its resend after a lost connection was lost too. Send it again only under the `request_id` the error names. |
| `:no_node` | No member of the ring could be reached. |
| `:bad_option`, `:bad_reply` | The call, or the node's answer, was malformed. |
| `:lagging_node` | A node answered the login with an older copy of the account than this client logged in with; it may not have applied a password change yet. Nothing was sent to it. Retry in a moment or use another node; the client keeps using the others. |
| `:password_changed` | The account's password changed after this client logged in (the same foreign copy seen again after 5 seconds, or from a second node). The client keeps no password, so it cannot log in again: start a new client with the new password. Every later dial returns this at once. |
| `:no_trust`, `:pin_mismatch`, `:key_changed`, `:rejected`, ... | A connection could not be made; these are the `Hoarddb.Link.Error` kinds. A wrong password is `:rejected`. |

Each verb has a bang variant (`Hoarddb.Bucket.get!/3`) that returns the result and raises the same error. `examples/errors.exs` triggers several of them and prints each message.

Two reads to know: `list` is node-local, so it answers only for the member you are connected to; `count` is exact, the node asked adds up every member's share.

## Examples

Each script reads `HOARDDB_ADDRESS`, `HOARDDB_USER`, `HOARDDB_PASSWORD` and `HOARDDB_FINGERPRINT` (and `HOARDDB_DATABASE`, default `app`) and stops with a message naming any that is missing. On a ring whose members have different keys, `HOARDDB_FINGERPRINT` may list them, comma separated. They use the bucket from step 2 and clean up the documents they make. The scripts are not in the Hex package: get them from [the examples folder on GitHub](https://github.com/hoarddb/hoarddb-elixir/tree/main/examples) or a clone, and run one from the clone's directory with `mix run examples/<name>.exs`.

| Example | Shows |
|---|---|
| `examples/documents.exs` | insert, get, update, list, count and delete of documents |
| `examples/queues.exs` | `fifoStore` and `lifoStore`: push, peek and pop, and the `Store` handle |
| `examples/hash_store.exs` | `hashStore`: put, get, take, list and count by key |
| `examples/btree_store.exs` | `btreeStore`: entries in key order and in-place counters |
| `examples/heap_store.exs` | `heapStore`: push by priority, pop the highest first |
| `examples/blob_store.exs` | `blobStore`: what it answers in this release (count) and the refusal for the rest |
| `examples/errors.exs` | a key that does not match, a wrong password, a refused write, an update of a document that does not exist |

## Status

Phase 1 is the client for a running ring: connect, trust, login, routing to the owner node, retries that never apply a write twice, every document verb, every store verb, and the errors above.

Not yet in the driver: connection pools, request pipelining, administration and DDL verbs (create database, bucket, user), leases, aggregates, get-many and batch calls, and URI connection strings. Create databases and buckets with the `hoarddb` command line for now.

## Clean room

The driver was written from hoardDB's own wire specification and test vectors. No other vendor's driver or BSON library was read or copied, and the BSON codec in `lib/hoarddb/bson` is ours. One runtime dependency: [`argon2_elixir`](https://hex.pm/packages/argon2_elixir) 5.0.0 (Apache-2.0), because OTP has no Argon2; it is called from a single module, `Hoarddb.Auth.Argon2id`.

## Tests

```bash
mix test
sh scripts/compliance.sh
scripts/live-ring.sh            # live tests on a three-node ring, see the script header
scripts/live-ring.sh --examples # runs every example against a three-node ring
```

## Licence

Apache-2.0. See `LICENSE` and `NOTICE`.
