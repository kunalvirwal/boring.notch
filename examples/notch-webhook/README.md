# Notch Webhook

A Boring Notch extension that lets scripts on your Mac show notifications in the
notch: an icon or app logo, a coloured title, a message, and an optional progress
ring. It also adds a **Webhook** tab listing recent notifications.

![Notch Webhook: notifications from scripts, then the Webhook tab](media/preview.gif)

```sh
notch "Build done" "api in 42s" --icon checkmark --color green --title-color green
notch "Claude" "needs approval" --app Claude --title-color "#D97757"
notch "Docker" "build finished" --app Docker --title-color "#1D63ED"
notch "Upload" "photos.zip" --id upload --progress 0.4 --duration 0
notch --dismiss upload
```

## How it works

The extension runs a small HTTP server **inside Boring Notch**, only while Boring
Notch is running and the extension is enabled. It listens on `127.0.0.1:47474`,
so only programs on this Mac can reach it, never other devices on your network.

- **Port 47474** is unassigned by IANA and below macOS's ephemeral range
  (49152+), so the system never hands it to another app. Change it in the
  extension's settings if you need to.
- **Every request needs the token** (`Authorization: Bearer <token>`), a random
  64-character value created on first run. The `notch` command reads it from
  `~/.config/boring-notch/notch-webhook.json`; you can also copy it from the
  extension's settings.
- **Browsers are refused**: requests with an `Origin` header, or a `Host` other
  than `127.0.0.1`/`localhost`, get 403. A web page cannot post to it.
- Limits: 512 KB bodies, 256 KB images, 120-byte titles, 500-byte messages,
  8 notifications in the notch and 50 in the tab, 32 connections, 5-second
  request timeout.

## Build and test

Needs full Xcode (not just the Command Line Tools).

```sh
bash examples/notch-webhook/build.sh     # dist/dev.kunalvirwal.notch-webhook.bnplugin + dist/NotchWebhook.zip
bash examples/notch-webhook/smoke.sh     # checks against the host's real runtime, plus renders
```

`build.sh` produces a universal (arm64 + x86_64) bundle. By default it is ad-hoc
signed. To sign with your certificate, for a host built with
`BN_TRUSTED_EXTENSION_TEAM_IDS` (see [docs/extensions.md](../../docs/extensions.md#trusting-your-own-team)):

```sh
BN_SIGN_IDENTITY="Apple Development" bash examples/notch-webhook/build.sh
```

Install `dist/NotchWebhook.zip` from **Settings → Extensions** and approve it.
Restart Boring Notch after replacing an installed build.

## Set up your shell

Nothing to export. When the extension starts, Boring Notch writes the port and
token to `~/.config/boring-notch/notch-webhook.json` (readable only by you), and
the `notch` command reads them from there, so it never triggers a macOS prompt
and picks up a regenerated token by itself. Your own scripts can read the same
file:

```sh
python3 -c 'import json,os;print(json.load(open(os.path.expanduser("~/.config/boring-notch/notch-webhook.json")))["token"])'
```

`NOTCH_TOKEN` and `NOTCH_PORT` still override the file if set (**Copy shell
setup** in the extension's settings gives both).

Then put the `notch` script on your `PATH`, for example in `~/.local/bin`:

```sh
ln -s "$PWD/examples/notch-webhook/notch" ~/.local/bin/notch
```

## The `notch` command

| Option | Meaning |
| --- | --- |
| `TITLE` `BODY` | Title beside the icon; message on the other side of the notch |
| `--icon NAME` | SF Symbol on a coloured tile, such as `message.fill`, `hammer`, `checkmark` |
| `--app NAME` | An installed app's real icon, by name (`Claude`, `Docker`, `WhatsApp`) or bundle ID |
| `--image PATH\|URL` | Any PNG or JPEG as the icon: a file or an `https://` URL, up to 256 KB |
| `--color C` | Icon tile and progress ring colour |
| `--title-color C` / `--body-color C` | Text colours |
| `--id ID` | Update or replace a notification instead of adding a new one |
| `--progress 0..1` | Show a progress ring |
| `--duration S` | Seconds to show; `0` keeps it until dismissed. Without it, the **Default duration** setting applies (6 unless changed) |
| `--priority P` | `passive`, `active` (default) or `timeSensitive` |
| `--dismiss ID` / `--clear` | Remove one or all notifications |

Colours are `#RRGGBB`, `#RRGGBBAA`, or a name: red, orange, yellow, green, mint,
teal, cyan, blue, indigo, purple, pink, gray, white.

## HTTP API

All endpoints take and return JSON. Send `Authorization: Bearer $NOTCH_TOKEN`.

```sh
curl -s localhost:47474/notify -H "Authorization: Bearer $NOTCH_TOKEN" \
  -d '{"title":"Deploy","body":"api 3/4 ready","icon":"shippingbox","color":"#3B82F6","progress":0.75,"id":"deploy"}'
```

| Endpoint | Body | Result |
| --- | --- | --- |
| `POST /notify` | `title`, `body`, `id`, `icon`, `app` (bundle ID), `image` (base64), `color`, `titleColor`, `bodyColor`, `duration`, `progress`, `priority` | `{"ok":true,"id":…}` |
| `POST /dismiss` | `{"id": …}` | 404 if not shown |
| `POST /clear` | none | Removes all |
| `GET /health` | none, no token needed | `{"ok":true}` |

Sending the `id` of a notification that is still showing updates only the
fields you include, which is how to move a progress ring or change a message in
place. Reusing the `id` of one that has already gone starts a new notification.

## Where notifications live

Nothing is written to disk. Notifications exist only in the extension's memory
inside Boring Notch:

- **In the notch**: up to 8 at a time. Each leaves when its duration ends (checked
  every second), when you dismiss it (`/dismiss`, `notch --dismiss`, or × in the
  tab), on `/clear`, or when a ninth arrives and the oldest is dropped.
- **Webhook tab history**: the last 50, newest first. Older ones drop off; the
  tab's **Clear** button empties it.
- **Everything is gone** when Boring Notch quits or restarts, or the extension
  is disabled, uninstalled or updated.

Settings (on/off, port, default duration, token) are kept in Boring Notch's
preferences, so they survive restarts. The port and token are also copied to
`~/.config/boring-notch/notch-webhook.json` for scripts.
