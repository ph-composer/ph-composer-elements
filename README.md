<p>
  <a href="https://ph-composer.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/ph-composer/ph-composer-design-system/main/design-system/assets/lockups/lockup-suite-horizontal-dark@2x.png" />
      <source media="(prefers-color-scheme: light)" srcset="https://raw.githubusercontent.com/ph-composer/ph-composer-design-system/main/design-system/assets/lockups/lockup-suite-horizontal@2x.png" />
      <img alt="PH-Composer" src="https://raw.githubusercontent.com/ph-composer/ph-composer-design-system/main/design-system/assets/lockups/lockup-suite-horizontal@2x.png" width="260" />
    </picture>
  </a>
</p>

# PH-Elements Library for PH-Composer

A SketchUp extension that connects [PH-Composer](https://github.com/ph-composer/ph-composer-skp) to a company Library in PH-Elements, BLDGTYP's hosted Catalog of Materials, Window Frames, and Window Glazing. PH-Composer stays free and usable without it.

[PH-Composer for SketchUp](https://github.com/ph-composer/ph-composer-skp) ·
[PH-Elements](https://elements.bldgtyp.com) ·
[Website](https://ph-composer.com) ·
[Security](#security-issues)

> **Status: 0.1.0, an early release for PH-Elements design partners.** Checked on macOS with SketchUp 2026, the one supported host for now; Windows and SketchUp 2023 to 2025 are not yet checked. Needs a PH-Composer build with the hosted Library connection seam (Library provider contract version 2, on PH-Composer's `main` since 2026-11-02). With an older PH-Composer, the extension loads, registers nothing, and prints one line to the Ruby Console. Connecting needs a PH-Elements account in a firm.

## What it does

- **Connect:** Opens the PH-Elements consent page in your web browser. You sign in there, choose the firm, and the page hands a one-time code back to SketchUp through a listener on `127.0.0.1`. SketchUp never sees your password, your Google account, or your second factor.
- **Read:** Loads your firm's Materials, Frames, and Glazings into PH-Composer's Library for the SketchUp session. The connection is read-only: it cannot change anything in PH-Elements. PH-Elements serves every saved record (its native API version 2); the extension maps each one to PH-Composer's fields and leaves out a record PH-Composer cannot accept, such as one with no name. A PH-Composer build with the skipped-rows view ([ph-composer-skp#379](https://github.com/ph-composer/ph-composer-skp/issues/379)) lists each one in the Libraries view by record ID with the reason; an older build drops it with one general note.
- **Check before use:** Before PH-Composer copies a Library record into a model, the extension asks PH-Elements whether that record is still current and the connection still allowed.
- **Disconnect:** Revokes the connection at PH-Elements and erases the local credential. You can also revoke it from PH-Elements under Account, Connections.

Copies already imported into a model are PH-Composer's and stay in the SKP, connected or not.

## Offline behavior

Without a network connection a Library load fails as unavailable and the last loaded rows stay on screen as stale; the connection itself stays, so the next load works once the network is back. Nothing in the model changes and imported copies keep working. The extension keeps no copy of Library rows on disk: rows live in memory for the SketchUp session only. Reconnecting is needed when the connection is revoked, passes its 30-day limit, or goes unused for seven days.

## Where credentials live

The refresh credential is kept in the operating system's credential store through PH-Composer (the macOS login Keychain; Windows Credential Manager), one item per connection, keyed by the connection's public ID. On macOS, PH-Composer builds after 0.2.0a6 keep separate items for each SketchUp version, so you connect once in each. Two more items sit beside it: `current`, the public ID of the connection in use (SketchUp's defaults reach disk only on a clean quit, so a crash would lose it there), and `revoke-owed-<issuer digest>`, the credentials a Disconnect, a replacement, or a failed sign-in has not yet heard the service revoke (at most eight, oldest dropped first; a dropped one still ends at the service's seven-day idle limit). A revoke that a quit or an outage interrupts is sent again at the next start and forgotten once the service answers. Nothing secret is written to the SKP, model attributes, SketchUp defaults, the Ruby Console, logs, or exports. SketchUp's defaults hold only, for developers, the development origin, and the public ID of a connection whose stored item the store would neither mark spent nor erase, so a restart never uses it.

## Install

Requires a PH-Composer build with contract version 2. Supported: macOS with SketchUp 2026. The code targets SketchUp 2023 or later (Ruby 2.7.2 or later), but other hosts are not yet checked.

1. Build the package: `make rbz` writes `build/ph_composer_elements.rbz`.
2. In SketchUp, open **Extensions > Extension Manager**, choose **Install Extension**, and pick the `.rbz`. Approve the unsigned-extension prompt if SketchUp shows one.
3. Make sure PH-Composer is enabled, then enable **PH-Elements Library**. Restart SketchUp if it loaded before PH-Composer.
4. In PH-Composer's Libraries setup, choose **Connect** beside PH-Elements and finish in the browser.

For a development checkout, copy `ph_composer_elements.rb` and the `ph_composer_elements/` directory into SketchUp's Plugins directory instead.

### Development origin

Production (`https://elements.bldgtyp.com`) is the default. A developer can point the extension at a local PH-Elements stack, on this computer's loopback interface only, from the Ruby Console:

```ruby
Sketchup.write_default("PhComposerElements", "developer_origin", "http://localhost:5173")
```

Clear it with an empty string. Any other host is refused.

## Development

```sh
make ci                                   # syntax, rubocop (after `bundle install`), console-output check, and tests
make test                                 # tests only; needs no bundler
make composer COMPOSER=../ph-composer-skp # run the connector inside PH-Composer's own code
```

`make composer` runs `tests/composer/` on PH-Composer's SketchUp stub and its real Library seam, connection manager, load polling, admission, use check, and copy, from a `ph-composer-skp` checkout. PH-Composer is AGPL and is never copied into this repository; CI checks out the pinned commit.

`make integration` runs the connector's whole flow headlessly against a local PH-Elements stack (the API and the web dev server), confirming the consent through the browser routes with a synthetic persona's dev session. See `tests/integration/local_stack.rb` for the setup. `make integration-composer COMPOSER=../ph-composer-skp` runs the same stack through PH-Composer's commands: Connect, each kind's load, a Material copy with its use check, and Disconnect (`tests/integration/composer_stack.rb`). Neither is part of `make ci`, and neither replaces a SketchUp host check.

CI runs `make ci` and `make composer` on Ruby 2.7.2 (SketchUp 2023, the floor) and 3.2.2. The extension uses the Ruby standard library and SketchUp's API only; rubocop is the one developer dependency. Tests use synthetic data only.

## Security issues

Report a suspected vulnerability privately to [phtools@bldgtyp.com](mailto:phtools@bldgtyp.com) (PH-Elements support), not in a public issue. Include the extension version and the steps to reproduce; never include a token, a credential, or customer data.

## License and contributions

Copyright 2026 BLDGTYP, LLC and contributors. Licensed under the [MIT License](LICENSE). Contributions use the [Developer Certificate of Origin](DCO.md); sign off every commit with `git commit -s`. Do not contribute licensed or private project data.

Started by [BLDGTYP, LLC](https://www.bldgtyp.com).
