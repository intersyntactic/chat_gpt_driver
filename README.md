# is_chat_gpt_driver

intersyntactic's ChatGPT driver: a service on a Unix socket that asks the
model through a ChatGPT plan, by "Sign in with ChatGPT". Agent loops hold no model credential and
have no network; they propose a call, the flight director decides it, and this
driver is the only piece that reaches OpenAI.

It exists because a driver that runs an agent CLI cannot say exactly what
the model sees: `claude -p` adds its own environment block (working folder,
OS, shell, date) to every request, and a model can repeat anything in its
input. This driver writes every byte of the request body itself.

## Install

With the Dart SDK:

```sh
dart pub global activate is_chat_gpt_driver
```

That puts two commands on your PATH (in `~/.pub-cache/bin`):

- `chat_gpt_driver_new_credential <account>` logs in to a ChatGPT plan once and
  writes the credential file ([Credentials](#credentials),
  [A credential for a host](#a-credential-for-a-host)).
- `chat_gpt_driver` runs the service. It reads `CHAT_GPT_DRIVER_SOCKET`,
  `CHAT_GPT_DRIVER_CALLER` and `STATE_DIRECTORY` from the environment
  ([Running as its own service](#running-as-its-own-service)).

## One call

One streamed `POST https://api.openai.com/v1/responses` per call, with
`Authorization: Bearer <access token>` and `accept: text/event-stream`. The
driver writes the whole body, so the model is only ever the one decided.
`request` is a `{tools, items}`, is_model_vocabulary's `ModelRequest`, and
nothing else. The driver builds the body from it with the same bytes for
the same request every time, since a replay is matched byte for byte:

  ```
  {"model":…,"instructions":…,"store":false,"stream":true,
   "prompt_cache_key":…,
   "include":["reasoning.encrypted_content"],
   "reasoning":{"effort":…},
   "input":[{"type":"additional_tools","role":"developer",
             "tools":[{"type":"function","name":…,"description":…,"parameters":…,"strict":false}]},
            …]}
  ```

  **Tools are `additional_tools` input items, never a `tools` field**, as
  Codex sends them for every model on the plan. An `additional_tools`
  item makes its tools callable from that point in the input on, and
  leaves everything before it unchanged. The offered `tools` are one such
  item at the head. The `namedTools` come next, named in one `developer`
  message ("These tools exist but are not defined yet, so they cannot be
  called until they are defined later in this conversation: …"). Each
  `NamedToolsDefined` item is an `additional_tools` item with those
  tools' full definitions, at its place in the items. Measured live, an
  appended `additional_tools` item keeps the prompt cache for everything
  before it. A call to a tool not yet defined comes back as proposed,
  like any other: the flight director decides.

  `UserSaid` and `AgentSaid` are `user` and `assistant` messages.
  `AgentCalledTools` is its continuation's reasoning items, as they came,
  then its text (if any), then one `function_call` per call with the
  `call_id`, the name as the model wrote it and the arguments text,
  unchanged. `ToolAnswered` is a `function_call_output` whose text starts
  with a line only the driver writes: `[tool ran]`, `[tool failed]` or
  `[refused by the flight director: nothing ran]`. A `function_call_output`
  has no error flag, and the first line is never the tool's own text, so a
  fetched page that says "refused" can't pass as the flight director. With no
  tools offered there is no head item. `strict: false`, because strict mode
  needs every property required, which the vocabulary doesn't enforce.
Anything else (an input array, a whole body, no items, a continuation
that isn't a list of items) is `NothingRan` without calling.

- **The system prompt is `instructions`.** The plan rejects a system-role
  input item.
- **One cache key per conversation.** ChatGPT sends a call to the server
  holding its prompt cache by the `session-id` header, so without one
  every call starts cold. A call names no conversation, so the key is a
  UUID drawn from a SHA-256 of the model, the instructions and the input
  up to and including its first user message, which every call of one
  conversation shares. The items before that are tools and notes many
  conversations share, so the user message is what tells them apart. It
  goes in
  the `session-id` header and as `prompt_cache_key`, as Codex sends
  both. Two conversations that start alike share a key, which costs
  nothing: their prefixes match, so their cache does too.
- **Nothing else is sent.** Not `max_output_tokens` (the plan refuses
  it). Measured in enspyrco/intersyntactic, "Reply with OK." and "Hi"
  are 15 input tokens: nothing is added above the system prompt.
- **Streaming.** Each `response.output_text.delta` is reported as it
  arrives: on the direct socket as it came, and to the logbook in pieces when
  the call's allow has a `stream` ([Streaming](#streaming-to-the-logbook)). On `response.completed` the reply is built from its
  output items or, when it lists none (it may with `store: false`), from
  the `response.output_item.done` items in order. With any
  `function_call` it is a `ProposedToolCalls`: each call's `call_id`
  (never the `fc_` item id), its name kept as sent (a name no tool could
  have is an `IllFormedName`, not a failure), and its arguments text as
  it came. The reply's reasoning items ride along as its
  `ProviderContinuation`, a JSON array of them as they arrived. The driver
  runs nothing. Without calls it is a `FinishedModelOutput`.
  `response.incomplete` (such as `max_output_tokens`) ran and spent
  tokens, so it is `Ran` too, as a `CutOffModelOutput` holding the text that
  came back; calls in it may be partial, so they are dropped.
- **Did anything reach OpenAI?** Before the POST, every failure is
  `NothingRan`. From the POST on it is `StoppedPartway`, since the
  conversation has reached OpenAI and the allowance may be spent:
  `response.failed`, `error`, a stream that ends early (never a short
  reply), a timeout, a lost connection, any HTTP error status, and a call
  whose id or arguments can't be carried (arguments that aren't a JSON
  object).
- **Usage.** Each reply carries a `ModelUsage` from the response's
  `usage`. OpenAI counts cached and cache-written tokens inside
  `input_tokens`; `ModelUsage.input` has them taken out, so `cacheRead`
  is `cached_tokens`, `cacheCreation` is `cache_write_tokens` (null when
  absent) and `context` adds back up to `input_tokens`. `contextWindow` is
  the model's `context_window` from the plan's `GET /v1/models`, read
  beside the first call on each account, kept, and read again for a model
  the list did not name. It is null when the list cannot be read or does
  not name the model, never a guess. The plan also lists a larger
  `max_context_window` behind an experimental setting; the smaller one is
  used.
- **HTTP errors** carry their code, such as
  `chatgpt: HTTP 429: subscription_sharing_usage_limit_exceeded: …`.
- **Ten minutes** at most per call.

Over HTTP with no `session-id`, a growing conversation barely hit the
prompt cache; enspyrco/intersyntactic fixed that with one WebSocket per
conversation, which also keeps each call on one server. The cache key
asks for the same thing over HTTP. Port the WebSocket only if cached
tokens stay low with the key sent.

## Credentials

A credential is the tokens from "Sign in with ChatGPT", OAuth with PKCE, and
its refresh token **rotates on every refresh and the old one dies**. So a
credential is state, not a fixed secret:

- **Each in its own file**, in a directory the driver's user owns and
  writes: systemd's `StateDirectory=`, never `LoadCredential=` (read-only).
  The file is named for the account. The service refuses to start
  when the directory is open to group or others.
- **Written before use.** A refresh writes the new credential to a temporary
  file beside the old and renames it over, then uses the new access token.
- **One refresh at a time.** Calls that find a refresh due all wait on the
  same one; two at once would spend the same refresh token and the second
  would kill the credential. `test/credential_file_test.dart` pins this.
- **When**: five minutes before the access token expires, never before the
  reply's `earliest_refresh_at`, never within a minute of the last.
- **A dead credential** (`refresh_token_reused`, `invalid_grant` and the like)
  refuses every call until a new one replaces it. A refresh that fails
  otherwise keeps using the token in hand until it expires.
- **In the log**, each refresh leaves exactly one line, never a token:
  `<file>: refreshed, good until <expires_at>`, or `<file>: refreshed but
  not written (…); a restart now loses this credential`, or `<file>: refresh
  refused: …; make a new credential with chat_gpt_driver_new_credential`, or `<file>: refresh failed: …`.
- **No token is ever printed**: `toString()` is `a chatgpt-oauth` or `an
  access token`, and logs carry status codes, never bodies with tokens.

A file is:

```json
{
  "kind": "chatgpt-oauth",
  "client_id": "oaiapp_…",
  "host_id": "urn:uuid:…",
  "access_token": "…",
  "refresh_token": "…",
  "id_token": "…",
  "expires_at": "2026-11-19T13:00:00.000Z",
  "earliest_refresh_at": "2026-11-19T12:01:00.000Z",
  "scopes": ["openid", "…", "chatgpt.tokens.use.direct"]
}
```

A credential without `chatgpt.tokens.use.direct` is identity only and cannot
spend the plan; the service will not start with one.

### A credential for a host

The OAuth redirect reaches `127.0.0.1` on the computer with the browser,
not the host, so log in on a laptop and copy the file over
([OpenAI's self-hosted VM guide](https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms)):

```
chat_gpt_driver_new_credential cam-chatgpt
scp ~/.config/intersyntactic/chat-gpt-driver/cam-chatgpt \
  host:/var/lib/intersyntactic-chat-gpt-driver/cam-chatgpt
rm ~/.config/intersyntactic/chat-gpt-driver/cam-chatgpt
```

`chat_gpt_driver_new_credential` takes the account, never a path, and always writes
to `~/.config/intersyntactic/chat-gpt-driver/` (mode 0700), outside any
checkout, so a credential can't be committed by accident.

Each host gets **its own credential**: a new client registration and a fresh
`ext_agent_host_id`, never a copy of another app's. Two holders of one
credential rotate each other's refresh token away. The host refreshes it from
then on, so the laptop's copy is stale at the host's first refresh. A host
whose credential has died gets a new one with `--again`, which keeps its
client and host id.

## Streaming to the logbook

When the flight director's allow of a call has a `stream`, the driver writes
the reply's text to the logbook while the model answers, as a preview the
flight director rules on piece by piece. Each entry is a root attached to the
call's decision, under the driver process's nonce, with a `seq` from 0:

- first a `model-text-retracted`, which withdraws whatever an earlier process
  wrote for the same call;
- then `model-text-piece`s, one write at a time: up to the last sentence end,
  or everything once some of it has waited 2 seconds, and never less than
  1 second after the last piece's write ended. A piece is never blank, since
  a blank post can't be sent, and holds at most 1,000 UTF-16 units; line
  breaks alone wait to lead the next piece.

The outcome carries the whole reply and never waits for a piece, so text not
yet written when the reply ends isn't written. If the logbook refuses a write
or doesn't answer, the stream ends there and the call goes on. The logbook's
sender table needs an `attaches-as:` line naming the driver's user for each of
the two kinds.

## Checking a unit before it goes live

`chat_gpt_driver --check`, run with the unit's own environment, makes every
check the unit makes before it reaches the logbook: the state directory, each
credential file, `DRIVER_NAME`, the run id and the logbook's socket paths. It
prints one line and exits 0:

```
check passed: would take model calls allowed to chat-gpt-driver from the logbook as uid <uid>, accounts: <names>
```

or exits 78 and says why the unit would not start, with no credential included.
It connects to nothing, writes nothing and refreshes no credential, so a deploy
can run it as the driver's own user on the live state directory, mounted
read-only, with no network.

## Running as its own service

```
CHAT_GPT_DRIVER_SOCKET=/run/intersyntactic-chat-gpt-driver/chat-gpt-driver.sock \
  CHAT_GPT_DRIVER_CALLER=airlock \
  chat_gpt_driver   # STATE_DIRECTORY from StateDirectory=
```

The unit needs `StateDirectory=intersyntactic-chat-gpt-driver` with
`StateDirectoryMode=0700`, which keeps the credentials from everyone else
whatever their files' modes. The flight director, whose user is
`airlock`, reaches the socket through
`Group=`, a callers group it joins, with
`RuntimeDirectoryMode=0750` and `UMask=0007`, so the socket is
group-writable. (`UMask=0077` would leave the flight director unable to connect.)
Run one instance per state directory: refreshes are one at a time within a
process, not across processes.

The driver connects to OpenAI itself and never through a proxy: `http_proxy`,
`https_proxy` and `no_proxy` in the unit's environment are ignored. That
settles the route, not who is on it: a network that intercepts TLS with a
certificate authority this host trusts could still read the traffic.

At start it loads the credentials and prints one line:

```
listening on <socket> for <caller>, accounts: <names>, reasoning effort: <effort>
```

`CHAT_GPT_DRIVER_REASONING_EFFORT` sets how hard the model reasons on a
call: `low`, `medium` (when unset), `high`, or `off` to
send no `reasoning` field. With none sent, the plan's model may not reason
at all. Each whole call logs how much of its output was reasoning.

Any configuration it cannot start with exits 78, including a state
directory with no credentials. `CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS=1` lets it
start with none, listening and refusing every call: for a rehearsal that
proves the binary, sandbox and socket without a live credential, never for the
live unit. SIGTERM and SIGINT close it cleanly.

The service reads who is calling from the socket as the kernel reports it
(`SO_PEERCRED`) and closes any other user's connection unanswered. A caller
writes one call as JSON and closes its side; the service answers one JSON
line per message and closes:

```
→ {"account":"cam-chatgpt","model":"gpt-6.1-sol","systemPrompt":"…","request":"{\"tools\":[],\"items\":[{\"kind\":\"user\",\"text\":\"Hi\"}]}"}
← {"kind":"reported","progress":{"kind":"modelTextArriving","text":"…"}}   (any number)
← {"kind":"finished","outcome":{"kind":"ran","output":<the ModelOutput>}}
← {"kind":"finished","outcome":{"kind":"nothingRan","why":"…"}}
← {"kind":"finished","outcome":{"kind":"stoppedPartway","why":"…",…}}
```

`{}` is a probe that never reaches the model:

```
← {"kind":"finished","outcome":{"kind":"nothingRan","why":"not a call: `account` is not an account"}}
```

The package holds no client for this wire: each caller, the flight director
included, writes its own, and holds no secret.
