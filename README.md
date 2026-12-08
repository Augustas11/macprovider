<p align="center">
  <a href="https://malibu.tech">
    <img src="docs/assets/banner.svg" alt="Malibu Apple - Native macOS app, CLI, and split-process MLX inference engine" width="100%" />
  </a>
</p>

<p align="center">
  <a href="https://malibu.tech"><strong>Website</strong></a> &middot;
  <a href="https://malibu.tech/console"><strong>Console</strong></a> &middot;
  <a href="https://portal.malibu.tech"><strong>Provider Portal</strong></a> &middot;
  <a href="https://malibu.tech/docs"><strong>Docs</strong></a> &middot;
  <a href="https://github.com/MalibuAI/malibu-apple/releases"><strong>Releases</strong></a>
</p>

<p align="center">
  <a href="https://github.com/MalibuAI/malibu-apple/releases/latest">
    <img src="https://img.shields.io/github/v/release/MalibuAI/malibu-apple?style=flat-square&color=ef8170&labelColor=0b2231" alt="Latest release" />
  </a>
  <img src="https://img.shields.io/badge/Apple_Silicon-M1_to_M5-0b2231?style=flat-square&logo=apple&logoColor=fbf9f5" alt="Apple Silicon M1 to M5" />
  <img src="https://img.shields.io/badge/runtime-MLX_%7C_macOS_14%2B-175c6e?style=flat-square" alt="Runtime: MLX on macOS 14+" />
  <img src="https://img.shields.io/badge/license-MIT-0b2231?style=flat-square" alt="License: MIT" />
</p>

---

**Malibu Apple** (`MalibuAI/malibu-apple`) is the native Apple Silicon node stack for the [Malibu](https://malibu.tech) network. It ships **`Malibu.app`** (the macOS desktop and menu-bar app), **`malibu-cli`** (the headless provider and consumer CLI), and **`malibu-engine`** (the isolated split-process MLX inference worker).

Any Apple Silicon Mac (M1 through M5) can join the Malibu pool with one command, serve quantized MLX models over an outbound-only WebSocket with zero open ports, sign cryptographic inference receipts, and earn payouts.

## Why Malibu Apple

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>Native <code>Malibu.app</code></h3>
      <p>Built in Swift for macOS 14+. Monitor GPU memory, active slots, earnings, and connected coding harnesses from the menu bar, with signed Sparkle updates.</p>
    </td>
    <td width="33%" valign="top">
      <h3>Split <code>malibu-engine</code></h3>
      <p>Model execution runs inside an isolated <code>malibu-engine</code> worker process backed by MLX and Metal, keeping UI responsiveness and lifecycle management separate from inference.</p>
    </td>
    <td width="33%" valign="top">
      <h3>Outbound-Only &amp; Signed</h3>
      <p>Zero inbound ports or port forwarding. Releases are Apple-notarized and checksum-verified, every response carries a signed receipt, and weights stay local on your Mac.</p>
    </td>
  </tr>
</table>

## Quickstart

### 1. Install on Apple Silicon (macOS 14+)

```bash
curl -fsSL https://get.malibu.tech/install.sh | bash
```

The installer verifies the signed release manifest, installs `Malibu.app` and `malibu-cli`, configures `launchd` supervision, runs hardware/network checks, and recommends an MLX model matched to your unified memory.

### 2. Headless Mac mini / Studio Fleet

For SSH-only Macs without a desktop session:

```bash
MACPROVIDER_HEADLESS=1 curl -fsSL https://get.malibu.tech/install.sh | bash
```

See the [headless Mac mini runbook](docs/runbooks/headless-mini-productization.md) for reboot persistence, signed upgrades, and clean uninstall.

### 3. Everyday Commands

```bash
malibu-cli status                 # node health, slot state, and active model
malibu-cli models list            # supported MLX models for this Mac
malibu-cli models switch <model>  # switch the served model
malibu-cli autotune               # benchmark and tune for unified memory
malibu-cli update                 # verify and apply the latest signed release
```

## Architecture

```text
  Apple Silicon Mac (macOS 14+)
  ┌──────────────────────────────────────────────────────────┐
  │  Malibu.app  /  malibu-cli                               │
  │  menu-bar UI · auth · autoupdate · local consumer proxy  │
  │                      │ local IPC                         │
  │                      ▼                                   │
  │  malibu-engine  (isolated MLX + Metal worker)            │
  │  model weights · KV cache · receipt signing              │
  └──────────────────────┬───────────────────────────────────┘
                         │ outbound WebSocket (no open ports)
                         ▼
  Malibu Core (MalibuAI/malibu-core)
  coordinator · pool admission · billing ledger · gateway
                         │
                         ├──▶  https://api.malibu.tech/v1
                         ├──▶  https://malibu.tech/console
                         └──▶  https://portal.malibu.tech
```

> **Trust boundary:** Prompts and responses traverse the Malibu gateway and coordinator for routing, billing, and receipt handling. Model weights remain on provider Macs. A valid receipt proves a provider signing key signed the canonical tuple; it does not by itself prove hardware attestation or model honesty.

## Local Consumer Mode

`malibu-cli consume` runs a loopback-only OpenAI-compatible proxy (`127.0.0.1:11435`) for local agents and IDEs while keeping your upstream Malibu API key in local custody with per-run bearer tokens and hard USD spend caps:

```bash
malibu-cli consume run \
  --credential-file ~/.config/macprovider/buyer-api-key \
  --budget-usd 5
```

Contract details live in [SPEC-045](specs/SPEC-045-local-consumer-endpoint-mode.md).

## Calling the Malibu API

Developers can call the live network directly with any OpenAI SDK at `https://api.malibu.tech/v1`:

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://api.malibu.tech/v1",
    api_key="<your-malibu-api-key>",
)

response = client.chat.completions.create(
    model="deepseek-v4.1-flash",
    messages=[{"role": "user", "content": "Hello from Malibu"}],
)

print(response.choices[0].message.content)
```

Create an API key in the [Malibu Console](https://malibu.tech/console) or read the [API Docs](https://malibu.tech/docs).

## Malibu Ecosystem

| Repository | Scope |
|---|---|
| [`MalibuAI/malibu-apple`](https://github.com/MalibuAI/malibu-apple) | Native Apple Silicon runtime (`Malibu.app`, `malibu-cli`, `malibu-engine`), signed macOS releases, and provider tooling *(this repo)* |
| [`MalibuAI/malibu-core`](https://github.com/MalibuAI/malibu-core) | Go coordinator, OpenAI-compatible gateway, receipt verifier, relay-blind privacy crates, and golden-path proofs |
| [`MalibuAI/malibu`](https://github.com/MalibuAI/malibu) | Web frontend, console, pricing, affiliate portal, and Mintlify documentation at `malibu.tech` |

## Repository Layout

| Path | Purpose |
|---|---|
| [`phase3-binary/`](phase3-binary/) | Swift packages for `Malibu.app`, `malibu-cli`, `malibu-engine`, installer, and MLX runtime |
| [`specs/`](specs/) | Normative protocol specifications (`SPEC-NNN-*.md`), `AUTHORITY.json`, and `CONFORMANCE.json` |
| [`schemas/`](schemas/) | JSON schemas for release manifests, journeys, and governance checks |
| [`security/`](security/) | Public release signing keys and verification keyrings |
| [`journeys/`](journeys/) | End-to-end journey definitions and signed verification evidence |
| [`docs/`](docs/) | Guides, architecture notes, and release/hardware runbooks |
| [`ops/`](ops/) &amp; [`scripts/`](scripts/) | Signed release train automation, notarization, and CI governance scripts |
| [`examples/`](examples/), [`test/`](test/), [`testdata/`](testdata/) | SDK examples, integration fixtures, and verification harnesses |

## Development

```bash
cd phase3-binary && swift test
python3 scripts/gen_spec_index.py --check
python3 scripts/check_spec_governance.py
```

See [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md) for the full contribution, testing, and release workflow.

## Security

Never commit API keys, signing keys, payout keys, `.env` files, prompts, or provider tokens.

To report a security vulnerability privately, use [GitHub Security Advisories](https://github.com/MalibuAI/malibu-apple/security/advisories/new) or follow [SECURITY.md](SECURITY.md).

## License

Malibu Apple is released under the [MIT License](LICENSE).
