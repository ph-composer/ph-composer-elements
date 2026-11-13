# Host-run tools

Development tooling for PH-Composer case LH1 and its reruns, written from PH-Elements' 06.8 runs
on 2026-11-03. Nothing here ships in the RBZ. Read-backs print statuses, codes and values; never a
credential.

| File | Use |
| --- | --- |
| `host_helpers.rb` | `PhElementsHost`: load into SketchUp through PH-Composer's host bridge; Library loads, catalog summaries, copies (create, keep-local, use-library), the connection rows with the pairing code, the stored credential's state, consent capture, a held replacement write for the forced-quit check, and an in-process offline switch |
| `port_collision.rb` | Run from a shell while a sign-in waits: binds the callback port as another program could, sends a forged callback, and counts what reaches the squatter |
| `rewrite_check.rb` | The deployed `/api/*` rewrite check: one real consent, the manifest through the static site and the direct API origin, header comparisons, then a disconnect that waits for its revoke and reports how it ended |

## Recipes

Load the helpers once per SketchUp process (from the ph-composer-skp checkout):

```sh
uv run tools/hostkit/host_bridge.py eval "load '<connector>/tools/host/host_helpers.rb'; PhElementsHost.connections"
```

**Consent without waiting on a reply.** The broker transaction lives 120 s. Start Connect and poll
for the result in the same turn, so a person's Allow lands inside the window:

```sh
uv run tools/hostkit/host_bridge.py eval 'PhElementsHost.capture_consent!; PhElementsHost.lifecycle("connect")'
for i in $(seq 1 30); do
  s=$(uv run -q tools/hostkit/host_bridge.py eval 'PhElementsHost.connection.status["state"]' | tail -1)
  [ "$s" != '"authorizing"' ] && break; sleep 4
done
```

`capture_consent!(open: false)` keeps the default browser closed and leaves the URL in
`PhElementsHost.consent_url` for a test browser to open and click.

**Forced quit during a credential replacement.** Hold only the replacement write and kill from the
shell when the marker appears. A bridge poll blocks while the connection lock is held, so poll the
file instead:

```sh
marker=$(mktemp -u /tmp/b8-held.XXXXXX)   # a fresh path, so a leftover marker cannot trigger the kill
uv run tools/hostkit/host_bridge.py eval "PhElementsHost.hold_replacement_write!('$marker'); PhElementsHost.load('materials')"
until [ -f "$marker" ]; do sleep 0.2; done; pkill -9 -x SketchUp
```

The next launch should read the spent marker (`PhElementsHost.credential_state` is `credential.spent`),
also when the connection was made in the same SketchUp process: the pointer is in the store
(`PhElementsHost.store_state`), not in `PrivatePreferences.json` (#12).

**Disconnect, then quit at once.** Disconnect and press Cmd+Q in the same second. On the next launch
`PhElementsHost.store_state["owed_revokes"]` reads 0 within a few seconds, and Account lists no
connection for this computer (#10).

**Loopback port collision.** Start Connect without opening the browser, then squat the port:

```sh
uv run tools/hostkit/host_bridge.py eval 'PhElementsHost.capture_consent!(open: false); PhElementsHost.lifecycle("connect")'
port=$(uv run -q tools/hostkit/host_bridge.py eval 'PhElementsHost.callback_port' | tail -1)
ruby <connector>/tools/host/port_collision.rb "$port" 90 &   # then open PhElementsHost.consent_url and Allow
```

Expected: `same_address_bind` `EADDRINUSE`, the forged callback answered `400` while the sign-in keeps
waiting, the real Allow ends `connected`, `squatter_connections` 0.

**Deletion while a copy waits (T05).** `PhElementsHost.hold_use_check!(marker)` holds the next
use-check 3 s before it is sent; delete or archive the row's record in the browser while the marker
exists. The copy should end `library.reload_required` with nothing written. `timed_copy` reports
the main thread's time in a copy (#9).

**Offline.** `PhElementsHost.offline!`, reopen the Model, load: the catalog reads `stale` with
`library.offline` and the connection stays `connected`. `PhElementsHost.online!` restores it. A
SketchUp binary started outside `open` loads no Ruby extensions; for a fresh-process offline launch,
quit SketchUp and start it through `open` with the dead proxy in its environment:
`open --env http_proxy=http://127.0.0.1:9 --env HTTP_PROXY=http://127.0.0.1:9 -a "SketchUp 2026" <model>.skp`.

**Undo and Redo.** Edit > Undo is disabled while the PH-Composer panel is the key window; use
`Sketchup.undo` and `Sketchup.redo` through the bridge, or Cmd+Z in the panel.
