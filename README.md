# Splash-MLX

A menu bar switchboard for local inference on Apple silicon. Click the icon, pick an engine, pick a
model, hit Start — then point your client at `http://127.0.0.1:8000` and you're done.

No window, no Dock icon. Everything lives in that little menu bar item.

It's only a front end. The engines below do all the actual model running; this project just launches
them, manages their flags, and shows you what's going on.

## What it does

Two tabs, each minding its own business, and **both can run at once**:

| Tab | Engines | What they serve |
|---|---|---|
| **Chat** | [Splash](https://github.com/incoai/splash) · [mlx-serve](https://github.com/ddalcu/mlx-serve) · vMLX | text / multimodal chat, OpenAI-compatible |
| **Image** | [sd.cpp](https://github.com/leejet/stable-diffusion.cpp) · [mfluxible](https://github.com/wesbiggs/mfluxible) | text-to-image and image editing |

Engines inside a tab are mutually exclusive — switching stops the old one. Chat and Image don't
interfere: separate processes, separate ports, separate model settings.

The menu is roughly this:

- **Engine** — switch engines. Affects this tab only.
- **Model** — pick what to load. Only models already on this machine, no cloud catalogs, no phantom
  entries. Model somewhere odd? Point at the folder in *Settings → Model folder*. There's always a
  *Custom…* entry if you'd rather type it yourself.
- **Start / Pause / Stop / Restart** — greyed out until they actually do something. Pause freezes the
  process: memory stays held, CPU goes quiet.
- **Settings** — appears once it's running. Each engine only shows options it actually understands,
  so you can't pick something that breaks the start.

While it runs you get speed, memory use, and the address to point your apps at. There's also a
temperature row — CPU and GPU temps plus total power draw, green / orange / red. That one works
whether or not a model is running, since it's about the Mac, not the engine.

## Install

```bash
git clone https://github.com/mmmrt/splash-mlx.git
cd splash-mlx
./build.sh
open /Applications/SplashMLX.app
```

`build.sh` writes straight into `/Applications`, so there's only ever one copy — no stale build
quietly winning Spotlight and making a rebuild look like it did nothing. If you only touched the UI
and don't want to pay for a weight reload:

```bash
SKIP_ENGINE_STOP=1 ./build.sh
```

Needs Xcode Command Line Tools, Apple Silicon, macOS 13+.

You'll also need at least one engine:

```bash
brew install incoai/tap/splash

brew tap ddalcu/mlx-serve https://github.com/ddalcu/mlx-serve && brew install mlx-serve

# vMLX: no brew formula — binary lives at ~/.local/bin/vmlx
# mfluxible: no formula either, a venv is enough
python3.12 -m venv ~/.mfluxible/venv && ~/.mfluxible/venv/bin/pip install mfluxible
# sd.cpp: unpack the release to /Applications/sd.cpp/
```

It finds engines on PATH and in the usual homes: brew prefixes, `~/.local/bin`,
`~/.mfluxible/venv/bin`, `/Applications/sd.cpp`.

## The temperature row

Apple doesn't hand out temperatures the easy way: `pmset -g therm` only reports thermal *warnings*
and usually prints nothing at all, and `powermetrics` has no smc sampler on recent macOS plus wants
root. So this reads the IOHID sensors through [macmon](https://github.com/vladkens/macmon), which is
optional. Install it and you get real degrees Celsius:

```bash
brew install macmon
```

Without it the row falls back to the system thermal state (`nominal` / `fair` / `serious` /
`critical`) and the menu shows a clickable install hint. It won't install macmon for you.

## Configuration

Settings live in `~/Library/Application Support/SplashMLX/config.json`, one section per engine, so
switching back and forth keeps each engine's model, port and flags as you left them. Chat and Image
keep fully independent state; `--status` prints both.

One thing worth knowing: with Splash, `--model` is only the name the API reports — **the weights
actually loaded come from `--model-dir`**. Switch one without the other and nothing errors: the
server starts, the API reports the new name, the old weights keep running. That's why the path
parameters travel as a group per model (`profiles.<owner/name>`) and are applied with no field-level
merging.

Tuning a setting afterwards doesn't silently save it — hit `Model ▸ Save current params for this
model` if you want it kept, otherwise it's just for this session.

## CLI

All read-only, for when something looks wrong:

```bash
Splash-MLX --status          # both tabs: engine, pid, state, port, model, launch args
Splash-MLX --states          # menu state-machine truth table + live state
Splash-MLX --models          # the four model scan roots and what each contributes
Splash-MLX --profiles        # per-model profiles and the 9 model-bound fields
Splash-MLX --dump-menu       # built menu with item availability
Splash-MLX --engine-flags    # which serve flags this engine accepts
Splash-MLX --thermal         # temperature from every available source
```

## License

MIT