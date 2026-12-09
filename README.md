# Splash-MLX

A menu bar control panel for local inference on Apple silicon. It drives four engines across two
independent tabs:

| Tab | Engines | What they serve |
|---|---|---|
| **Chat** | **[Splash](https://github.com/incoai/splash)** · **[mlx-serve](https://github.com/ddalcu/mlx-serve)** · **vMLX** | text / multimodal chat (OpenAI-compatible) |
| **Image** | **[sd.cpp](https://github.com/leejet/stable-diffusion.cpp)** · **[mfluxible](https://github.com/wesbiggs/mfluxible)** | text-to-image and image editing |

mfluxible is a streaming HTTP API built on [mflux](https://github.com/filipstrand/mflux)
(Qwen-Image, FLUX, Z-Image and friends). vMLX serves the vMLX-format models from `~/Models` and is
tuned for the Ornith JANG_4M family (defaults measured on real hardware: 12 s to ready,
102.2 tok/s at 400 tokens).

**Chat and Image run at the same time** — they are separate processes with separate pidfiles,
ports and model settings. Start a chat model and generate images without stopping either. Within
each tab the engines are mutually exclusive: switching engines stops the old one.

There is no window and no Dock icon — it lives entirely in the menu bar.

**The engines do all the real work.** This is only a front end: everything that actually runs a
model belongs to the projects above.

## What it does

Click the icon and a menu pops up. Two top-level menus, one per tab; each changes to match the
engine selected in that tab.

- **Engine** — Chat: Splash / MLX Serve / vMLX. Image: Mfluxible / sd.cpp. Switching stops the old
  engine in that tab only; the other tab keeps running.
- **Model** — pick the model to load. Only models already downloaded on this machine are listed —
  no phantom entries, no cloud catalogs. For the LLM engines the list comes from the engine you
  picked (for mlx-serve, its `list` output filtered to chat/completion types — image models never
  leak into the LLM menus); for mfluxible it is the Hugging Face cache, checked for complete
  snapshots and mapped back to the engine's own model keys. A *Custom…* entry is always there if
  you want to type a model yourself. Models somewhere weird? Point at the folder yourself in
  *Settings → Model folder*.

  For Splash the list is assembled from four places, all filtered through one predicate
  (`isServableSplashPackage`) so the rules never diverge: the App-managed store
  (`~/Library/Application Support/Splash/models`), the Hugging Face cache (`models--owner--name`),
  the sibling packages in the current model's owner folder, and — new in this release — the whole
  `~/Models` library walked two levels deep as `owner/name`. The fourth source is what makes a
  model reachable when it lives in a *different* owner directory than the one currently loaded;
  previously only the current owner was ever expanded, so `~/Models/unsloth/…` was structurally
  invisible while `~/Models/dealignai/…` was loaded. Run `Splash-MLX --models` to see the four
  roots and the final list.

- **Start / Pause / Stop / Restart** — greyed out until they actually do something. Pause freezes it:
  memory stays held, CPU goes quiet.
- **Settings** — shows up once it is running. Each engine has its own options, and an option only
  appears if that engine really understands it — so you cannot pick something that breaks the start.

While it runs you can watch how fast it is going, how much memory it is using, and the address to
point your apps at. With an image engine selected, that address serves an image API instead of a
chat one — see [Image generation](#image-generation-mfluxible) and
[Image generation (sd.cpp)](#image-generation-sdcpp).

The menu also shows how hot the machine is — CPU and GPU temperature, colour-coded green / orange /
red as it climbs, next to total power draw. That row works whether or not a model is running, since
it is about the Mac, not the engine. See [Temperatures](#temperatures) for the optional dependency.

## Image generation (mfluxible)

One image engine runs [mfluxible](https://github.com/wesbiggs/mfluxible), a resident HTTP server for
text-to-image (and strength-based image-to-image) on Apple silicon. One process serves one model.

Splash-MLX configures it entirely through environment variables — there are no server flags to
probe, so the Settings menu shows the variables it sets instead:

| Setting | Env var | Default |
|---|---|---|
| Model | `MFLUXIBLE_MODEL` | `qwen-image-2.1` |
| Quantize | `MFLUXIBLE_QUANTIZE` | `8` (8-bit; `4`, or `none` for full precision) |
| LoRA paths | `MFLUXIBLE_LORA_PATHS` | — (comma-separated `.safetensors`) |
| LoRA scales | `MFLUXIBLE_LORA_SCALES` | — |
| Port | `MFLUXIBLE_PORT` | `8420` |
| Output dir | `MFLUXIBLE_OUTPUT_DIR` | engine default |
| MLX cache MB | `MFLUXIBLE_MLX_CACHE_LIMIT_MB` | engine default `1024` (positive integer, or `none`) |
| MLX wired MB | `MFLUXIBLE_MLX_WIRED_LIMIT_MB` | not set (positive integer only) |

The two memory knobs are optional and deliberately injected **only when non-empty**, so leaving a
field blank keeps the engine's own default rather than pinning one from the UI. `MLX cache MB` caps
MLX's reuse cache; the engine's own benchmarks show why a cap matters — uncapped, the cache grew to
8.6 GB on top of 10.1 GB of weights and generations degraded from 6.9s to 104.6s once the machine
started thrashing, while capping at 1 GB brought the same runs back to ~5s. `MLX wired MB` locks
weights so other processes cannot evict them between generations; keep it above the model's resident
size but well below the GPU recommended working set (`mx.device_info`
`max_recommended_working_set_size`), since wiring too much starves the rest of the system. Note the
two accept different values: only the cache variable understands `none`, so a `none` typed into the
wired field is rejected in the UI rather than passed through to a start-up error.

It also sets `MFLUXIBLE_CONFIG=none` so a stray `mfluxible.toml` can never leak unknown keys into
the start, and it deliberately does **not** set `HF_ENDPOINT` — weights are meant to be on disk
already (the model list only shows complete local snapshots).

**The API is OpenAI-compatible**, so any OpenAI client works. With mfluxible running:

```bash
# base URL http://127.0.0.1:8420  ·  model name = the mfluxible key  ·  no API key (localhost)
curl -s http://127.0.0.1:8420/v1/images/generations \
  -H "Content-Type: application/json" \
  -d '{"model":"qwen-image-2.1","prompt":"a red apple on a white table","size":"1024x1024"}'
```

Other endpoints: `/v1/images/edits` (image-to-image, multipart), `/v1/models`,
`/mfluxible/v1/images/generations` (native, full parameter set), `/sdapi/v1/txt2img` (A1111),
`/health`, and a browser harness at `GET /` — which is what the menu's **Open Web UI** opens.
It binds to `127.0.0.1` only; exposing it anywhere else is your call (mfluxible supports optional
HTTP Basic auth via `MFLUXIBLE_BASIC_AUTH_USERNAME` / `MFLUXIBLE_BASIC_AUTH_PASSWORD`).

Best results with Qwen-Image-2.1, per the model's own docs: **40 steps, guidance 1.0** (it is
trained to be sampled without CFG), and **1024px or larger** — small sizes turn fine detail into a
pixel grid. LoRAs trained with mflux load here via the two LoRA settings above; a LoRA is baked in
at startup, so changing it restarts the engine.

## Image generation (sd.cpp)

The other image engine runs [stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp)'s
`sd-server` against a local `.gguf` (diffusion model), a text encoder (`--llm`) and a VAE. All three
paths are required — the menu shows a warning at the top until they are set.

It exposes an OpenAI-compatible image API on port `1234` by default, plus a native
`/sdcpp/v1/img_gen` endpoint with a structured `lora[]` array (the server **ignores** inline
`<lora:name:1.0>` in prompts — it just tokenises them as text).

### Sampling quality: scheduler matters more than steps

Measured with Q5_K_M / 512×512 / 15 steps / cfg 7.0 / seed 777. "Midtones" is the share of pixels
in the 20–235 range — the engine's `flux` default crushes 45% of the image into blown highlights:

| Scheduler | Midtones | Blown white | Sharpness |
|---|---:|---:|---:|
| **smoothstep** (default here) | **84.35%** | 2.74% | **14.38** |
| beta | 82.73% | 2.07% | 13.29 |
| discrete | 79.93% | 2.81% | 10.89 |
| flux (engine default) | 54.16% | 1.05% | 9.24 |
| karras | 48.75% | 14.49% | 9.28 |
| exponential | 43.44% | 19.10% | 6.46 |

`flux` is what the engine itself selects for Qwen-Image even when `--scheduler` is omitted
(log: `get_sigmas with Flux scheduler`), so "restore default" cannot fix it. The menu exposes all
six measured options with their tradeoffs.

**Steps:** 10 is enough with smoothstep (sharpness 14.59 vs 14.38 at 15, 13.81 at 20).
**CFG:** keep 7.0 in sd.cpp — cfg 1.0 produces a checkerboard grid here (flip-rate 0.655 vs 0.317
at 7.0), even though Qwen-Image's own Diffusers pipeline defaults to guidance 1.0. The sigma
schedulers differ, so the upstream value does not transfer. **Resolution dominates runtime:**
512² ≈ 2.1 s/step (~32 s for 15 steps); 1024² ≈ 19–25 s/step (~5 min). All sigma presets were
measured to carry a fine grid and are only useful for draft previews.

**Switching engines** from sd.cpp to mfluxible stops the sd-server first. A splash process that
dies underneath the UI is reported as `stopped (engine exited)` rather than being stuck at
`waiting for model` — pidfile liveness alone is not treated as service health.

## Temperatures

Apple silicon does not hand out temperatures through the usual commands:

- `pmset -g therm` reports only thermal *warnings*, and normally prints nothing at all
- `powermetrics` has no `smc` sampler on recent macOS, and refuses to run without root

So Splash-MLX reads the IOHID temperature sensors instead, via **[macmon](https://github.com/vladkens/macmon)** —
a sudoless monitor for Apple silicon. It is an optional dependency:

```bash
brew install macmon
```

With macmon installed you get real degrees Celsius. Without it the row falls back to the system
thermal state (`nominal` / `fair` / `serious` / `critical`), which is always available and needs no
extra tool, and the menu offers a clickable hint with the install command. Nothing else is affected.

Splash-MLX never installs macmon for you — that is your call. After installing it, the temperature
shows up within five seconds; no restart needed.

## Install

```bash
git clone https://github.com/mmmrt/splash-mlx.git
cd splash-mlx
./build.sh
open /Applications/SplashMLX.app
```

`build.sh` writes **directly to `/Applications`**, so there is only ever one copy — an old
`~/Applications` build could otherwise win Spotlight / login-item resolution and make a rebuild
look like it had no effect. It also stops any managed engine (and its children) before replacing
the bundle, so no orphaned process is left holding a port or tens of GB of memory.

When you only changed the UI or the model list and do not want to pay for a weight reload, keep the
engine alive across the rebuild:

```bash
SKIP_ENGINE_STOP=1 ./build.sh
```

The engine is spawned into its own session (`POSIX_SPAWN_SETSID`), so `pkill`-ing the App does not
take it down; the rebuilt App re-adopts it through the pidfile and reports `running (managed)`
instead of spawning a second process on a port it does not own. Leave it off when the engine binary
or the launch arguments changed — those need a real restart to take effect.

Needs Xcode Command Line Tools (`xcrun swiftc`, `iconutil`), Apple Silicon and macOS 13+.

You also need at least one of the engines:

```bash
brew install incoai/tap/splash

brew tap ddalcu/mlx-serve https://github.com/ddalcu/mlx-serve && brew install mlx-serve

# vMLX: no brew formula — binary lives at ~/.local/bin/vmlx (VMLX_BIN overrides)

# mfluxible: no brew formula yet — a venv is enough
python3.12 -m venv ~/.mfluxible/venv && ~/.mfluxible/venv/bin/pip install mfluxible

# sd.cpp: release binary at /Applications/sd.cpp/ (sd-cli + sd-server)
```

Splash-MLX finds the engines anywhere on PATH, plus the usual homes: brew prefixes,
`~/.local/lib/mlx-serve`, `~/.local/bin/vmlx`, `~/.mfluxible/venv/bin` for mfluxible
(`MFLUXIBLE_BIN` overrides), and `/Applications/sd.cpp` for sd.cpp.

Model weights for mfluxible go in the standard Hugging Face cache
(`~/.cache/huggingface/hub/models--<org>--<name>`). The menu lists a model only once its pinned
snapshot is complete — a half-downloaded repo is not a model.

## Per-model settings vs. global settings

Settings fall into two classes, and only the first one is tracked per model.

**Per-model (9 fields, stored in `Config.profiles` keyed by model name).** Switching a model
applies that model's group as a whole:

| Field | Flag | Notes |
|---|---|---|
| `serveModelDir` | `--model-dir` | the directory the engine actually loads |
| `mmproj` | `--mmproj` | separate vision projector for GGUF |
| `draftModel` | `--draft-model` | speculative-decoding draft head |
| `revision` | `--revision` | branch / tag / commit |
| `languageOnly` | `--language-only` | skip vision prep and loading |
| `maxContext` | `--max-context` | `auto` = the model's native window |
| `pleMemory` | `--ple-memory` | PLE table cap |
| `expertMemory` | `--expert-memory` | expert store cap |
| `maxMemory` | `--max-memory` | total memory budget |

**Global (one value shared by every model).** Port, host, API key, allowed origin, cache and
disk-cache limits, concurrency, timeouts, sampling defaults, reasoning effort, temperature row,
theme, login item, model-folder overrides. Changing one of these affects whichever model is
loaded — they are bound to the process, not to the weights.

The split is not cosmetic. With Splash, `--model` is only the ID the API reports; the weights
actually loaded come from `--model-dir`. Switching "model" without switching `--model-dir` gives a
failure with no error at all: the server starts, the API reports the new name, and the old weights
keep running. That is why these nine travel as a group and are applied with no field-level merging
(a merge would leak the previous model's `--model-dir` into the new one).

**Saving is explicit.** Two moments write to `profiles`:

1. **First run / first switch to a model** — the current values are adopted into a profile for it
   (`adoptCurrentModelProfileIfNeeded`). Idempotent: an existing entry is never overwritten.
2. **`Model ▸ Save current params for this model`** — saves/overwrites the profile for the model
   that is selected right now.

Tuning a setting afterwards does **not** silently rewrite the profile — otherwise a value you meant
for this session only would quietly become permanent. Save it explicitly when you want it kept.

**No profile yet means the three path fields are cleared.** Selecting a model with no stored
profile blanks `serveModelDir`, `mmproj` and `draftModel`; the performance fields are left alone.
Path fields say *what the model is*, so a stale value makes the engine start cleanly under the new
name while running the old weights — clearing them degrades to an honest error or Hub resolution.
Clearing context/memory would only make you re-enter numbers, so those stay.

**Only Splash has this.** The `--model` / `--model-dir` pairing is a Splash-specific semantics;
mlx-serve and mfluxible have no equivalent, so `Save current params for this model` appears only
under the Splash engine. Inspect every profile with `Splash-MLX --profiles`; switch through the
same code path as the menu with `Splash-MLX --profiles --set-model <name>`.

## Configuration

Settings live in `~/Library/Application Support/SplashMLX/config.json`, with one section per engine,
so switching back and forth keeps each engine's model, port and flags as you left them. Chat and
Image keep independent state (engine, pid, port, model, run state) — `--status` prints both slots.

Three levels of state, in order of scope:

| Scope | Where | Example |
|---|---|---|
| This machine | `config.json` top level | port, host, cache limits |
| This engine (per tab) | `chatEngine` / `mlx` / `mfluxible` / `sdcpp` / `vmlx` sections | that engine's flags |
| This model | `profiles.<owner/name>` | `--model-dir`, `--mmproj`, context, memory |

Only the last one follows the weights. See
[Per-model settings vs. global settings](#per-model-settings-vs-global-settings).

Useful read-only diagnostics from the CLI:

```bash
Splash-MLX --status          # both tabs: engine, pid, state, port, model, args
Splash-MLX --states          # menu state-machine truth table + live state
Splash-MLX --models          # the four model scan roots and what each contributes
Splash-MLX --profiles        # per-model profiles and the 9 model-bound fields
Splash-MLX --dump-menu       # built menu with item availability
Splash-MLX --engine-flags    # which serve flags this engine accepts
Splash-MLX --thermal         # temperature from every available source
```

Settings changes apply on restart; the UI asks whether to restart the affected tab. A menu option
only appears if the installed engine actually accepts the underlying flag — unknown flags are
greyed out with a reason instead of being silently dropped at start-up.

## License

MIT
