# Changelog

## 0.12.0

- **A call's text is written to the logbook while the model answers**, when the call's allow has a `stream`, and never otherwise. Each entry is a root attached to the call's decision: a `model-text-retracted` first, then `model-text-piece`s, each up to a sentence end, or all there is once some has waited 2 seconds, and never less than 1 second after the last one's write ended. No piece is blank or over 1,000 UTF-16 units: blank text leads the next piece, and a longer wait goes in several. It is a preview: the outcome still carries the whole reply and never waits for a piece, so text not yet written when the reply ends isn't written. A write the logbook doesn't record ends the stream and is logged; the call goes on. The serving entry says `streamsModelText`. The driver's user needs an `attaches-as:` line for both kinds.
- A surrogate pair OpenAI splits between two text deltas stays whole; each half was U+FFFD.
- **`chat_gpt_driver --check`**, run with a unit's environment, makes every check the unit makes before it reaches the logbook, then prints `check passed: would take model calls allowed to chat-gpt-driver from the logbook as uid …, accounts: …` and exits 0, or exits 78 saying why. It connects to nothing, writes nothing and refreshes no credential.
- A unit's `LOGBOOK_READ_SOCKET` and `LOGBOOK_WRITE_SOCKET` must be absolute paths. A refusal of `DRIVER_NAME` or `INVOCATION_ID` no longer prints its value.
- `takeLoopOfAllowedModelCalls` takes a `log`, and `askAsAllowed` a `report`.
- **An image withheld from the model is sent as its placeholder text**, in the image's place in the tool's answer, so the model knows it can ask for it again. A shown image is sent as before. On `is_model_vocabulary` ^0.11.1, where a tool result's images are `ImageInToolResult`.
- **Breaking:** `ChatGptPlans.ask`'s `report` gets each piece's text as a `String`, and `ReplyPieceLine` holds one (`text`, was `piece`), since `ModelTextArriving` is deprecated. The socket's lines are the same bytes.
- `chatGptDriver` is a `ModelDriver` from `is_driver_vocabulary` ^0.1.0, no longer from the take loop.
- On `is_driver_unit_take_loop` ^0.11.0, which logs each time the logbook's subscription ends and each time it has caught up; `is_flight_director_entries` ^0.6.0, where a model call's allow is read only when it names this driver; `is_agent_loop_entries` ^0.6.0, `is_logbook_vocabulary` ^0.12.0, `is_logbook_client` ^0.17.0, `is_node_vocabulary` ^0.1.1, `is_outcome_vocabulary` ^0.6.0 and `is_unix_socket_user_check` ^0.6.0. For the tests, `is_logbook_service` ^0.18.0 in place of `is_logbook`, `is_action_vocabulary` ^0.6.0, `is_flight_rules` ^0.34.0 and `is_driver_version_check` ^0.11.0.

## 0.11.0

- **Breaking: what the driver holds for a ChatGPT plan is a credential, not a sign-in.** `ChatGptSignIn` is `ChatGptOAuthCredential`, `SignInFile` is `CredentialFile` (`credential`, was `signIn`), and `TokenRefused.signInAgain` is `newCredentialNeeded`. A credential file's `kind` is `chatgpt-oauth` (was `chatgpt-sign-in`); a file with the old kind is refused, so a live one has its `kind` rewritten when this deploys. The command is `chat_gpt_driver_new_credential` (was `chat_gpt_driver_sign_in`), the variable `CHAT_GPT_DRIVER_ALLOW_NO_CREDENTIALS` (was `CHAT_GPT_DRIVER_ALLOW_NO_SIGN_INS`), and the start line says `accounts:` (was `model sign-ins:`). A dead refresh says `the credential is dead: …`.
- **Breaking: a call goes out as an account.** On `is_model_vocabulary` ^0.10.0 and `is_account_vocabulary` ^0.2.0: `ModelSignInName` is `Account`, and the socket call's `signIn` key is `account`. On `is_flight_director_entries` ^0.4.0, `is_agent_loop_entries` ^0.4.0 and, for the tests, `is_action_vocabulary` ^0.4.0 and `is_flight_rules` ^0.32.0. A call's settings in a decision say `account`, and a decision written before is refused, so this deploys with the flight director and the socket's callers.

## 0.10.2

- On `is_trajectory_os_user_vocabulary` ^0.4.0 (every OS user name starts with its agency), through `is_driver_unit_take_loop` ^0.9.0, `is_flight_director_entries` ^0.3.0 and `is_agent_loop_entries` ^0.3.0; dev: `is_logbook` ^0.17.2, `is_flight_rules` ^0.30.0, `is_action_vocabulary` ^0.3.0. Only file and program drivers' names change, so this model driver's name and what it takes are unchanged.

## 0.10.1

- On `is_flight_director_entries` ^0.2.0: a decision is read with `readForDriver(body, chatGptDriver)`. 0.2.0 drops the check that an allow to a suit's driver was decided on the trajectory its suit is assigned to (is_logbook 0.17.2 makes it at the take), which never applied to a model driver, so what this driver takes is unchanged.

## 0.10.0

- **Breaking: the r4 move.** Allows are read as the flight director's decisions, `flight-director-decision-on-action` (`FlightDirectorDecisionOnAction.readForDriver`, as a model driver every suit shares), from `is_flight_director_entries` ^0.1.0 in place of `is_airlock_api`; an `airlock-decision-on-action` entry is no longer read. The model request and its pieces come from `is_agent_loop_entries` ^0.2.0. On `is_model_vocabulary` ^0.8.0 (`ModelOutput`, `ModelInputItem`, `items` for `turns`, `ModelTextArriving`), `is_logbook_vocabulary` ^0.11.0 in place of `is_logbook_format`, `is_node_vocabulary` ^0.1.0 in place of `is_shapes`, `is_logbook_client` ^0.16.0, `is_driver_unit_take_loop` ^0.8.0, `is_outcome_vocabulary` ^0.5.0, `is_unix_socket_user_check` ^0.5.0 and `checked_json` ^0.7.6. `is_driver_version_check` is now for the tests only.
- **Breaking: a request is a `{tools, items}` `ModelRequest`, and nothing else.** `ChatGptPlans.ask` takes one; the input-array form is gone. On the socket, a call's `request` text is decoded once where the call is read, and anything else is `NothingRan` without calling.
- **Breaking:** a refused tool result reads `[refused by the flight director: nothing ran]`, the same words as the Claude Code driver.
- **Breaking:** on the socket, a piece of the reply is `{"kind":"modelTextArriving",…}`, where it was `replyArriving`.
- Text from OpenAI that JSON can't carry (a noncharacter or a lone surrogate, written plainly or as an escape) is kept with U+FFFD in its place: in the reply, in a tool call's arguments, in a failure's message, in the models list, and in a token reply. Before, `checked_json` 0.7 would refuse the whole event, and the call would stop partway; in a token reply, a bad `scope` would have lost a refresh token OpenAI had already rotated, and a bad `error_description` would have hidden that the refresh token was dead. A token holding U+FFFD is still no token. A models list that isn't JSON no longer clears the context windows already known. A refusal's words, cut to 200 characters, get U+FFFD for half a surrogate pair the cut leaves.
- The socket server writes a line JSON can't carry in a form it can (an outcome as the take loop's fixed outcome of the same truth), and a call that fails in any other way ends that call alone: the server keeps serving.
- A read the logbook doesn't grant this driver is reported as "no entry … held or granted to this driver", since the logbook answers both alike.
- The event stream is split into lines by `LineSplitter`, where each line copied the rest of the buffer.
- Requests and continuations are written as `checked_json` 0.7 writes JSON: the keys of each object in `input` are sorted. The same request still gives the same bytes every time.
- `planUsage` is null on a call that goes over a socket: a socket has headers only on its handshake, and dart:io doesn't expose them.
- Calls go over a WebSocket kept per conversation (`wss://` beside the endpoint, `OpenAI-Beta: responses_websockets=2026-02-06`), so a later turn can reuse the prompt cache. A turn whose input starts with exactly what the socket already holds (the earlier input and the reply, as the next request carries it, checked by SHA-256 fingerprint) is sent as a continuation: `previous_response_id` and only the new items. Any other turn is sent whole. A continuation the server no longer holds is resent whole on the same socket, since the server ran nothing. A socket that closes before its first event is not resent, since the server may have begun the call: the call stops partway, and the next one opens a new socket. Each socket pings every 30 seconds, so one that died while idle is closed before anyone sends on it. A call goes as a POST, as before, when no socket opens, its conversation's socket is held by another call, or the socket it took had already closed. Sockets close after 10 minutes idle or 55 minutes open.
- The driver's log says how each call went: over a socket, whole or continuing, or why it went over HTTP.

## 0.9.0

- A reply carries `planUsage` when ChatGPT's response headers report the plan's rate limits: each `x-<id>-primary-…` and `x-<id>-secondary-…` window becomes a `PlanWindow` (used percent ÷ 100, window minutes, reset time), `x-codex-…` as the general limit and any other family named by its `limit-name` header or its id. A response with none leaves it null, which says nothing about the plan, not that it is unlimited. Statuses are null: the headers say how much is used, not whether calls are let through.

## 0.8.0

- A tool result carrying images is sent to the model, where it was refused as `NothingRan`. Its `function_call_output` holds an `output` array: the driver's `[tool ran]` line and the tool's text as one `input_text`, then one `input_image` per image, as a data URL with the media type read from the image's bytes. A result without images is sent as the same string as before.

## 0.7.1

- `bin/stopped.dart`, the driver unit's stop hook: infra runs it as `ExecStopPost=`, as the driver's user, and it writes `driver-process-stopped` for `DRIVER_NAME` to `LOGBOOK_WRITE_SOCKET`. It is `is_driver_unit_take_loop`'s `driver_process_stopped.dart`.
- On `is_airlock_api` ^0.39.0 and `is_driver_unit_take_loop` ^0.3.3. An outcome for a driver that threw now names only the exception's type, since its text may quote the action's input. The airlock's refusal of an entry it didn't decide, which shares the decision kind, is now skipped as not for this driver, where it would have been logged as an unreadable decision.

## 0.7.0

- **Breaking:** on `checked_json` ^0.6.0, `is_outcome_vocabulary` ^0.3.0, `is_model_vocabulary` ^0.7.0, `is_airlock_api` ^0.36.0, `is_logbook_client` ^0.12.0 and `is_driver_unit_take_loop` ^0.3.0, and now `is_shapes` ^0.8.0 directly, since `is_airlock_api` no longer re-exports its ids.
- On the socket, a `StoppedPartway` whose `done` is unknown is written with no `done` key, where it was written `"done":null`. The airlock's socket reader on `is_outcome_vocabulary` 0.2.0 reads a missing `done` as null, so either order of deploy reads it.
- A `{tools, turns}` request with a tool result carrying images is refused as `NothingRan` before anything is sent. `is_model_vocabulary` 0.7.0 added images to `ToolRan`; this driver doesn't send them yet, and sending the text alone would let the model answer as if it had seen them.
- Refusals no longer repeat what the sender wrote: an unexpected key, a key named twice and a bad sign-in are refused without the key or value. A number too large for a double, or a fraction whose nearest double is whole (`2.0000000000000001`), is now refused in a request rather than sent.
- When the logbook refuses a take or an outcome because the driver process that took the chain is still alive, the take loop now retries instead of giving up.

## 0.6.0

- The driver can take model calls from the logbook, as a unit of a driver, when `DRIVER_NAME` names the driver; unset, it serves the socket as before. With `DRIVER_NAME` set it needs `INVOCATION_ID`, `LOGBOOK_READ_SOCKET` and `LOGBOOK_WRITE_SOCKET`, refuses to start if the socket's, the effort's or the rehearsal's (`CHAT_GPT_DRIVER_ALLOW_NO_SIGN_INS`) variables are also set, since a unit with no sign-in would end live allows, writes its driver process serving entry, and carries out each model call the airlock allows the driver through `is_driver_unit_take_loop`.
- A call's texts are read from the logbook: its `model-request` entry and each `model-request-piece`, each on the decision's own trajectory as the logbook says, joined and checked against their sha256. Anything that fails is `NothingRan`, before anything is sent. The outcome is written after the take, as the airlock writes one.
- The sign-in, model and effort come from the decision's `grantedCall`. Effort is `is_model_vocabulary`'s `Effort`, sent as spelt, so a granted `xhigh` reaches OpenAI; `CHAT_GPT_DRIVER_REASONING_EFFORT` now also takes `xhigh`, `max` and `ultra`.
- A whole reply is no longer lost when the plan's context-window lookup is slow: the lookup is awaited after the reply arrives, outside the call's time limit, on the socket and the logbook alike.
- **Breaking:** `ReasoningEffort` is gone; `ChatGptDriver.start` takes an `Effort`. Asking the model is `ChatGptPlans.ask`, which the socket and the logbook both use.
- On `is_airlock_api` ^0.34.0, `is_logbook_format` ^0.5.0, `is_logbook_client` ^0.11.0 and `is_driver_version_check` ^0.4.0. A decision is read with `readForDriver`: one switch takes an allow of a model call to this driver, and skips a deny or another driver's allow. Every decision is read whole, so one that can't be read is logged whichever driver it is for.
- `DRIVER_NAME` must name a model driver; a file, program or web driver is refused at start.

## 0.5.0

- **Breaking:** on `is_outcome_vocabulary` ^0.2.0 and `is_model_vocabulary` ^0.6.0, which the logbook's taker and `is_airlock_api` need. The socket's lines are now this package's own `SocketAnswerLine` (`ReplyPieceLine`, `OutcomeLine`), since 0.2.0 removed `ProgramMessage`. They are byte for byte what 0.1's `encodeProgramMessage` wrote, so the deployed airlock reads them unchanged; a test pins the bytes.

## 0.4.0

- **Breaking:** `Tokens` has no public constructor; `TokenReply.parse` is the only way to make one, and it refuses an empty access or refresh token, so a `Tokens` never holds one. `ChatGptSignIn.fromTokens` takes the `Tokens` itself, with `idTokenIfNone` and `scopesIfNone` for what the reply may leave out, instead of each field as a loose value.
- Every JSON the driver reads goes through a `JsonObject` and its readers rather than map patterns: stream events, output items, the models list, error bodies, the token reply and the credential file.
- OpenAI's replies are read as before: a field of the wrong kind counts as absent. One difference: an integer field written as a whole number with a decimal point (`5.0`), such as `output_index` or a token count, is now read rather than skipped.
- The credential file, which the driver writes itself, is read strictly. A refusal names the field and what it should be (`` `scopes` is not a list of strings ``, `host_id is empty`), never its value. An `id_token` that is not a string is refused rather than dropped.

## 0.3.12

- Published on pub.dev. `dart pub global activate is_chat_gpt_driver` installs two commands: `chat_gpt_driver`, which runs the service, and `chat_gpt_driver_sign_in`, which signs a ChatGPT plan in and writes its sign-in file. The sign-in command's usage and error lines now name it `chat_gpt_driver_sign_in`; nothing else changed.

## 0.3.11

- JSON nested more than 512 deep is now refused instead of stopping the driver. With checked_json 0.4.0, a call on the socket or a request inside one nested about 5,000 deep (a 10 KB body) ran out of stack while the driver walked it, and a `StackOverflowError` is not caught, so the service stopped. Now the call is answered `NothingRan` (`not a call: objects and lists nested more than 512 deep`, or the same reason for the request) and the driver keeps listening. A request exactly 512 deep is still sent unchanged. The replies from OpenAI (stream events, models, error bodies) and the token reply go through the same decoder, so the limit holds for them too; the tests drive only the call and the request. This comes from moving to checked_json ^0.5.0. The lock also moves is_model_vocabulary from 0.5.0 to 0.5.1, which only allows checked_json ^0.5.0 and changes no code.

## 0.3.10

- A credential file the driver can't read no longer has any of its text in the refusal, which reaches the journal when the service starts. A `kind` that isn't `chatgpt-sign-in` was printed verbatim (`not a kind of model sign-in: <kind>`), and a key written twice was named (`duplicate key "<key>"`), so a secret pasted into either place reached the log. A file that isn't JSON is now refused as `credential is not JSON the driver reads (at character N)`: the position only, never the decoder's own message, which could quote the file in a future Dart release.

## 0.3.9

- Every request now goes straight to OpenAI: the model call, the models lookup beside it, and the token refresh. dart:io's `HttpClient` reads `http_proxy` and `https_proxy` from the environment by default, so if either was set in the unit's environment, the access token and the rotating refresh token went through that proxy. Over https, a proxy saw only the host it was asked to connect to, unless the host trusted a certificate authority that let it read the traffic. There is no setting to choose a proxy: the route is not configurable.
- A reply from OpenAI that is not UTF-8 now ends the call as `StoppedPartway` (`chatgpt: a reply that is not UTF-8`), and a token reply that is not UTF-8 is a `TokenRefused` with code `unreadable`. Both used to throw a `FormatException` that nothing caught: the caller got no answer, and an uncaught error at the top level stops the service.
- Any other exception in a call now ends it with an outcome, so every caller is answered and the service keeps running. Before anything is sent it is `NothingRan` (`<sign-in>: failed before sending: <type>`), and from the POST on it is `StoppedPartway` (`chatgpt: the driver failed: <type>`), since the plan may be spent. Errors, which are bugs, are still not caught.
- The `/models` lookup beside a call has a client of its own. It used to share the call's client, and when a call ended early, closing that client could cut the lookup off. That lost the context window, and in a narrow case following a redirect it threw an Error nothing caught.

## 0.3.8

- Named tools are sent. A `{tools, turns}` request no longer has a `tools` field: every tool is an `additional_tools` input item, as Codex sends them for every model on the plan. The offered tools are one item at the head of the input. The `namedTools` are listed by name in one `developer` message after it. Each `NamedToolsDefined` turn is an `additional_tools` item at its place, with those tools' full definitions. A live probe on 30 Nov showed that the model calls a tool defined partway through, and that appending such an item keeps the prompt cache for everything before it (2,304 cached tokens, the same as an exact repeat). A request with named tools used to be refused with `this driver does not send named tools yet`.
- The cache key is now drawn from the input up to and including its first user message, not from the first item alone. The first item is now the offered tools, which many conversations share, so a key from it alone would put them all under one key.
- A request without named tools sends its offered tools in the head item instead of the `tools` field. The model sees the same tools; the request bytes differ from 0.3.7's, so a replay recorded on 0.3.7 doesn't match byte for byte.

## 0.3.7

- Every call now carries a cache key for its conversation, in the `session-id` header and as the body's `prompt_cache_key`, the way Codex sends both. Codex's source says ChatGPT uses `session-id` to send a call to the server that holds its prompt cache. Without it, a live probe on 30 Nov got 0 cached tokens on a 2,694-token call whose first 2,560 tokens had been sent 10 s earlier. A call names no conversation, so the key is a version 8 UUID from a SHA-256 of the model, the instructions and the first input item, which every call of one conversation shares. The same request still makes the same bytes. An input-array request's `input` is still spliced in as its own bytes; only the key is added beside it.

## 0.3.6

- Drops is_effects, which is broken up, for is_outcome_vocabulary ^0.1.0 and is_model_vocabulary ^0.5.0. The call is read with `ModelCall.fromJson`, and pieces of the reply are written with `ReplyArriving.toJson`. Every message the driver writes has the same bytes as before.
- A call with a key besides `signIn`, `model`, `systemPrompt` and `request` is now refused, where it used to be read with the extra key ignored. The airlock writes exactly those four, so nothing it sends changes meaning.
- A refused call's reason is worded by is_model_vocabulary now: the `{}` probe answers `not a call: \`signIn\` is not a string`, where it answered `not a call: modelCall.signIn: not a string`.
- A `{tools, turns}` request with named tools (is_model_vocabulary 0.5's `namedTools` and `NamedToolsDefined`) is refused before anything is sent: `this driver does not send named tools yet`. Dropping them would hide tools from the model without a word. Under 0.3.5 such a request failed to read at all, so nothing that worked stops working.

## 0.3.5

- Moves to checked_json ^0.4.0, is_model_vocabulary ^0.4.0 and is_effects ^0.19.0. In checked_json 0.4.0 a `JsonObject` is a read-only class rather than an extension type, and nothing inside one can change. The driver makes one only through `JsonObject.parse`, and never casts a map to one or writes into a decoded value, so no code changed. No codec changed, so this deploys in any order.

## 0.3.4

- Moves to checked_json ^0.3.0, is_model_vocabulary ^0.3.0 and is_effects ^0.18.0. checked_json is now a dependency, not only a dev one: every JSON text the driver reads from outside (the airlock's call, the request and its continuation, each streamed event, the models list, an error body, a token reply and a credential file) goes through `decodeJsonRefusingDuplicateKeysAndUnsafeIntegers`. An object that names a key twice, or an integer past 2^53 - 1, is refused where `jsonDecode` kept the last value without a word. A refused call or request says why (`not a call: duplicate key "signIn"`), and a refused event reads as unreadable. The airlock encodes its calls from typed values, so they never repeat a key; a request is refused only if a turn carries an integer that large, such as one a model wrote into a tool's input, which is_model_vocabulary 0.3.0 now refuses at the airlock too. No codec changed, so this deploys in any order.

## 0.3.3

- Moves to is_effects ^0.17.0. It no longer re-exports the model types, so the driver imports them from is_model_vocabulary (already a dependency, still 0.2.0). No codec changed between is_effects 0.15 and 0.17: this driver and an airlock on either version read each other byte for byte, so it deploys in any order. The driver's behaviour doesn't change.

## 0.3.2

- A `{tools, turns}` call now asks for a reasoning effort, `"reasoning":{"effort":…}` after `include`. Without one, the plan's model may not reason at all, so a reply that proposes calls had no reasoning items to carry back. The service reads `CHAT_GPT_DRIVER_REASONING_EFFORT`: `low`, `medium` (when unset), `high`, or `off` to send none. Its start line now ends `reasoning effort: <effort>`. A JSON-array request is sent as its own bytes, as before, with no effort.
- Each whole call logs how much of its output was reasoning (`<sign-in> <model>: reasoned N of M output tokens`, or `reasoning not reported`). `ModelUsage` has no field for it.

## 0.3.1

- Relocks is_web_address_vocabulary to 0.1.2 (it comes in through is_effects), so this build locks the same versions of the shared packages as every other build that ships with agent_loop 0.9: is_effects 0.15.0, is_model_vocabulary 0.2.0, and the newest of every other is_* package. In 0.1.2, `WebPath.parse('')` returns `WebPath.root` instead of null. The driver never calls `WebPath`, so its behaviour doesn't change.

## 0.3.0

- **Breaking:** is_effects ^0.15.0. `Refused` is gone, and every failure says whether anything reached OpenAI: `NothingRan` before the POST (a bad call, an unknown sign-in, a bad request, a sign-in that can't give a token), `StoppedPartway` (with `done` null) from the POST on (any HTTP error status, a failed or truncated stream, a timeout, a lost connection). A caller must move to is_effects 0.15.0 before this driver is deployed: an older one can't read `nothingRan` or `stoppedPartway`. The `{}` probe now answers `{"kind":"nothingRan",…}`.
- `request` may be a `{tools, turns}` `ModelRequest` (is_model_vocabulary ^0.2.0). The driver builds `input` and `tools` from it with the same bytes every time, offers tools with `strict: false`, and asks for `reasoning.encrypted_content`. A JSON array is still taken as the `input` itself, as before.
- A reply that calls tools is a `ProposedToolCalls`: each `function_call`'s `call_id`, its name as sent, and its arguments text unchanged, with the reply's reasoning items kept as a `ProviderContinuation`. The driver runs nothing. A `ToolAnswered` turn goes back as a `function_call_output` whose first line, `[tool ran]`, `[tool failed]` or `[refused by the airlock: nothing ran]`, only the driver writes.

## 0.2.5

- A successful token refresh logs one line once the new sign-in is written: `<sign-in file>: refreshed, good until <expires_at>`. It holds no token. Before, only a failed refresh logged anything, so the journal couldn't show that one had happened. If the write fails, the existing `refreshed but not written` line is logged instead, never both.

## 0.2.4

- is_unix_socket_user_check ^0.2.1. The driver asks `decide` for a verdict and, when it refuses a caller, logs one line saying why (`refused a caller: not allowed: …` or `refused a caller: unread: …`) before closing the socket. 0.2.1 keeps that line to one line even when the OS error text holds a line break. Who it admits is unchanged: only `Allowed` gets in.

## 0.2.3

- is_effects ^0.14.3, which moves `SignIn` into `is_sign_in_vocabulary` and re-exports it, and whose `decodeAddressPrefix` refuses keys other than `origin` and `pathPrefix`. The driver uses neither; no behaviour change.

## 0.2.2

- is_effects ^0.14.2, which moves the web-address types into `is_web_address_vocabulary` and re-exports them. The driver uses none of them; no behaviour change.

## 0.2.1

- is_effects ^0.14.1. Its breaking changes since 0.9.0 (file reads, web requests, program names) touch nothing the driver uses; the model call, `ModelReply` and `ProgramMessage` codecs are unchanged.

## 0.2.0

- **Breaking:** one class, `ChatGptDriver`, is the driver and owns its socket: `ChatGptDriver.start(signIns, caller:, socket:, …)` binds and serves, and `close()` stops it. `ChatGptDriverService` is gone, and `ChatGptDriver` no longer implements `AsksTheModel`: the only way to ask it is over the socket.
- **Breaking:** `package:is_chat_gpt_driver/service.dart` is gone, with `ChatGptDriverSocket`. A caller now writes its own client: connect to the socket, write one call as JSON and close the write side, then read one JSON line per message until `{"kind":"finished",…}` (the README shows each line).
- The socket protocol is unchanged.

## 0.1.0

- `ChatGptDriver`: `AsksTheModel` through a ChatGPT plan's Responses API, with `request` as the `input` array sent as its own bytes and the rest of the body written by the driver.
- `SignInFile`: a sign-in kept in its own writable file, refreshed one at a time and written before its new token is used.
- `ChatGptDriverService` and `ChatGptDriverSocket`: the driver as its own service, answering only the airlock's user.
- `bin/sign_in.dart`: signs a host in from a computer with a browser.
