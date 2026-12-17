# Homelab

A Boring Notch extension that shows your homelab's Prometheus metrics as tiles:
**stats**, **gauges** and **graphs**, arranged however you like in the notch and
in a scrolling dashboard in the drop-down **box**. It reads Prometheus directly
or through Grafana's datasource proxy.

![The Homelab tab in the notch](media/notch.png)
![The box](media/box.png)

![Homelab in the notch, then the box](media/dashboard.gif)

## Design

### Prometheus does the work

Every tile is one **PromQL expression**. The extension sends it as-is and draws
what comes back; it never aggregates, rates or resamples anything itself.

| Tile | Request | What it shows |
| --- | --- | --- |
| **Stat** | `query_range` (40 points) with sparkline, else `query` | The latest value, big, with an optional sparkline |
| **Gauge** | `query` | A 270° arc between Min and Max, with threshold bands |
| **Graph** | `query_range` | Up to 12 series, legend from `{{label}}` templates, hover crosshair |

Graphs ask for about 60 points per grid column (`step = range / points`, never
finer than 15 s), so Prometheus downsamples before sending and a series never
holds more than 180 points. If a query returns
several series, Stat and Gauge show the first: wrap it in `sum()`, `avg()` or
`max()` to choose. Tiles that ask the same question share one request.

### Never hammer a server that isn't there

The server is reached over a VPN that may be down, so the connection is a small
state machine:

```
          ┌──────── power button ────────┐
          ▼                              │
  Off ── on ──▶ Checking ──ok──▶ Live ───┤   Live: tiles on screen refresh every
                  ▲  │                   │         "Refresh metrics every" seconds
                  │  └─unreachable──▶ Offline   Offline: no metric queries at all;
                  │                     │       only `query=1` every "Check
                  └── every N seconds ──┘       reachability every" seconds
```

- **Off** (the power button in the notch, the box or Settings) sends nothing.
- **Offline**: when any request can't connect (no route, refused, DNS failure,
  connect timeout), every metric query stops at once. Only the reachability
  check runs, on the interval you set (5 s to 1 hour, default 30 s). The pill
  counts down to the next check; click it to check now.
- Each refresh round sends **one request first**; only if it succeeds do the
  rest go out (at most four at a time). A VPN that drops costs one request.
- A **network change** (the VPN interface coming up or going down) triggers one
  check two seconds later, so it reconnects without waiting out the interval.
- **Only visible tiles are queried**: the notch tab while it's open, the box
  while it's open. Nothing refreshes in the background. While queries succeed,
  the reachability check is skipped.
- Paused on sleep, lock and fast user switching. Media snapshots are opted out.
- A reachable server that rejects you (401/403, a wrong Grafana datasource) goes
  to **Error** and stops querying too.

Requests use a small HTTP/1.1 client on Network.framework: one short connection
each, a hard connect timeout (default 4 s), an 8 MB response cap, no redirects.
That also lets plain `http://` homelab URLs work without App Transport Security
exceptions in the host.

### How much it keeps

Nothing about your metrics is written to disk; only the dashboard layout is
saved. In memory, each tile keeps just its latest response. The **Keep history
for** setting (default **30 minutes**, up to 7 days) caps every graph and
sparkline: tiles can show less, never more, and lowering it drops older points
at once.

### Settings at a glance

| Setting | Default | Range |
| --- | --- | --- |
| Enabled (also the power button) | on | |
| Check reachability every | 30 s | 5 s – 1 h |
| Refresh metrics every | 15 s | 5 s – 1 h |
| Connect timeout | 4 s | 1 – 30 s |
| Keep history for | 30 minutes | 5 minutes – 7 days |
| Minimal tiles (also the square button in the box) | off | |

**Minimal tiles** drops every tile's background and border, so only the data
carries colour: graph lines and the area under them, gauge arcs, and figures
past a warning or critical threshold. Everything else is white or grey.

![Minimal tiles in the box](media/box-minimal.png)

### Layouts

Two boards, each a grid of cells. A tile has a position and a size in cells.

- **Notch**: a fixed grid, 6 × 2 by default (3–8 columns, 1–3 rows).
- **Box**: 6 columns and as many rows as you need; it scrolls. Up to 64 tiles.

Press **Edit** (✎ in the notch, **Edit** in the box) to arrange tiles: drag a
tile to move it, drag its corner to resize, **Pack** to close gaps. The target
cell shows green where it fits and red where it doesn't. Double-click a tile, or
use its ⚙︎, to open the inspector in the box. **Box | Notch** at the top of the
box switches which layout you're editing; the Notch page shows it at real size.
Right-click any tile to duplicate it, copy it to the other board or delete it.

![Editing in the box](media/box-edit.png)

![Editing tiles: picking a tile, its query, type and size](media/edit.gif)

### A tile

| Field | |
| --- | --- |
| Title | What the tile is |
| Type | Stat, Gauge or Graph |
| PromQL | The expression. **Run** tries it and shows the series count, value or Prometheus's error. **Templates** fill in common node_exporter queries |
| Legend | Graph series names, Grafana-style: `{{instance}}`, `{{job}} on {{instance}}` |
| Unit, Decimals | None, short (1.2k), percent 0–100 or 0–1, bytes, bytes/s, bits/s, durations, °C, custom suffix |
| Time range | 5 minutes up to the **History** setting, for graphs and sparklines |
| Min, Max | Gauge scale and graph Y axis; empty is automatic |
| Warning, Critical | Turn the value orange or red; **Lower values are worse** flips them |
| Colour | The tile's accent; graphs give further series the next colours |

The dashboard is saved in Boring Notch's preferences. **Export to Clipboard** /
**Import from Clipboard** in Settings move it as JSON.

## Connect

**Settings → Extensions → Homelab**:

- **Prometheus**: the URL, for example `http://10.0.0.5:9090`. A path prefix
  from a reverse proxy works (`https://lab.example/prometheus`).
- **Grafana**: Grafana's URL, a service account token (Viewer is enough), and
  the Prometheus datasource's UID (**Find** lists them). Queries go to
  `/api/datasources/proxy/uid/<uid>/api/v1/…`, so Grafana's own auth applies.
- **Authentication**: none, a bearer token, or a username and password. Secrets
  are kept in your Keychain, never in preferences.
- **Allow self-signed certificate** for an `https` server with your own CA.
- **Test** tries the settings before you save them.

If your Mac asks whether Boring Notch may find devices on your local network,
allow it: a homelab address on your LAN needs it.

## Build and test

Needs full Xcode (not just the Command Line Tools).

```sh
bash examples/notch-homelab/build.sh   # dist/dev.kunalvirwal.notch-homelab.bnplugin + dist/Homelab.zip
bash examples/notch-homelab/smoke.sh   # about a minute; renders to $TMPDIR/notch-homelab-renders
```

The smoke test loads the bundle through the host's real extension runtime,
points it at a fake Prometheus on `127.0.0.1:47993`, and checks that nothing is
queried while no tile is on screen, that each refresh is one request per
distinct query, that a dropped server gets only the reachability check (no
metric queries), that queries resume when it returns, that Off sends nothing at
all, and that a hidden tab only checks reachability. It also unit-tests the
formatting, PromQL result parsing and grid packing.

Install `dist/Homelab.zip` from **Settings → Extensions**. Restart Boring Notch
after replacing an installed build.
