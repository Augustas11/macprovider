#!/usr/bin/env python3
"""Throwaway-key lab release for `deepseek/deepseek-v4-flash-abliterated` (#2530 item 3.6).

scripts/native_mtp_rehearsal_release.py builds the lab (`--mode rehearsal`) and signing
(`--mode production-inputs`) releases for Inkling 2 Mini only. This lab wrapper reuses those
builders unchanged and rebinds the model constants to the abliterated DeepSeek V4-Flash row and
its `deepseek_v4_dspark_v1` tuple:

  * model key, artifact id and store triple of the catalog row (autotune-artifacts-source.json);
  * family adapter `deepseek_v4_dspark_v1`, state class `stageable_rewindable`, quantization
    `mlx_mxfp4_mxfp8` (uint32 packed, uint8 e8m0 scales, block 32, the sidecar's only accepted
    shape), proposal depth DEPTH (DSpark block size 5), qualified_slots 4 with
    max_native_active_rows 1, complete_window_bytes_by_depth from the lab harness's DeepSeek
    formula (NativeMTPHardwareE2EFamily.completeWindowBytesByDepth) at the prompt cap;
  * CB entry kernel `deepseek-v4-row-pool-decode-v1` (PagedKVAttachGate's DeepSeek bridge),
    max_served_slots 4 (backend family `deepseek_v4` once a cached-turns entry is cut);
  * self-check challenge prompt: the token ids of the frozen DSpark request `code-3` from
    scripts/lab/dsv4/dsv4-dspark-requests.json (same tokenizer, 8f9f37ca...), depth DEPTH.

usage (from the source tree root, Python 3.12, as the Inkling command; MACPROVIDER_SRC=<tree> when
this file runs from outside it):
  python3.12 scripts/lab/2530/dsv4_abliterated_rehearsal.py [--depth 5] [--max-prompt-tokens 32768]
      <every native_mtp_rehearsal_release.py argument except --profile>
"""
from __future__ import annotations

import json
import os
import pathlib
import sys

# The source tree whose builders run: MACPROVIDER_SRC (a Studio job ships this file beside a clone
# of the measured commit), else the tree this file is in.
ROOT = pathlib.Path(os.environ.get("MACPROVIDER_SRC") or pathlib.Path(__file__).resolve().parents[3]).resolve()
sys.path.insert(0, str(ROOT))

import scripts.native_mtp_rehearsal_release as rr  # noqa: E402

MODEL_KEY = "deepseek/deepseek-v4-flash-abliterated"
TARGET = ("aug11/DeepSeek-V4-Flash-0731-MXFP4-MLX-abliterated", "93580c7832b77d6ed29dece0dfb026ea91ecd3a4",
          "c4373972754de5f271744dfcb0a98cd156a4200802a87b8e23344f8be78a6478")
REQUESTS = ROOT / "scripts/lab/dsv4/dsv4-dspark-requests.json"
CHALLENGE_REQUEST = "code-3"
CHALLENGE_ID = "native-mtp-selftest-deepseek-v4-flash-abliterated-0001"
DS_TOKENIZER_SHA256 = "8f9f37ca37fdc4f5fd36d5cf4d3b0e8392edb4e894fd10cc0d70b4957c8633cf"
QUALIFIED_SLOTS = 4


def window_bytes(context: int, depth: int) -> list[int]:
    """NativeMTPHardwareE2EFamily.completeWindowBytesByDepth for .deepseekV4."""
    context = max(1, context)
    windows = 43 * 128 * 512 * 2
    pools = 21 * ((context + 3) // 4) * (512 + 128) * 2 + 20 * ((context + 127) // 128) * 512 * 2
    pending = 21 * 4 * 4 * (1024 + 256) * 4 + 20 * 128 * 512 * 4 * 2
    return [(d + 1) * (windows + pools + pending + 43 * 4096 * 4 * 2) + 3 * 128 * 512 * 2 for d in range(depth + 1)]


def challenge_ids() -> list[int]:
    doc = json.loads(REQUESTS.read_text("utf-8"))
    if doc.get("tokenizer_sha256") != DS_TOKENIZER_SHA256:
        raise SystemExit(f"{REQUESTS} tokenizer is not the DeepSeek V4-Flash tokenizer")
    ids = [r["ids"] for r in doc["requests"] if r["name"] == CHALLENGE_REQUEST]
    if len(ids) != 1 or not ids[0]:
        raise SystemExit(f"{REQUESTS} has no request {CHALLENGE_REQUEST}")
    return ids[0]


def rebind(depth: int, max_prompt: int) -> None:
    rr.INKLING_KEY_ID = "dsv4-abliterated-native-mtp-rehearsal-test-v1"
    rr.INKLING_MODEL_KEY = MODEL_KEY
    rr.INKLING_ARTIFACT_ID = "mlx-mxfp4"
    rr.INKLING_FAMILY_ADAPTER = "deepseek_v4_dspark_v1"
    rr.INKLING_TARGET = TARGET
    rr.INKLING_DEFAULT_PROMPT_TOKEN_IDS = challenge_ids()
    rr.INKLING_CB_DEFAULT_MAX_SERVED_SLOTS = QUALIFIED_SLOTS
    rr.INKLING_CB_DEFAULT_KERNEL_IDENTIFIER = "deepseek-v4-row-pool-decode-v1"
    rr.INKLING_BACKEND_FAMILY = "deepseek_v4"

    tuple_input, challenge, projection, cb_entry = (
        rr.inkling_tuple_input, rr.inkling_challenge_entry, rr.inkling_projection_entry, rr.inkling_cb_policy_entry)

    def ds_tuple_input(facts, identity, **kw):
        kw["proposal_depth"], kw["max_prompt_tokens"] = depth, max_prompt
        doc = tuple_input(facts, identity, **kw)
        e = doc["entry"]
        quant = identity.get("quantization") or {}
        if quant.get("kind") != "mlx_mxfp4_mxfp8":
            raise SystemExit(f"identity quantization.kind {quant.get('kind')!r} is not mlx_mxfp4_mxfp8")
        e.update({
            "mtp_state_class": "stageable_rewindable", "cache_state_classes": ["stageable_rewindable"],
            "qualified_slots": QUALIFIED_SLOTS, "max_native_active_rows": 1,
            "complete_window_bytes_by_depth": window_bytes(max_prompt, depth),
        })
        e["ordinary_baseline"]["qualified_slots"] = QUALIFIED_SLOTS
        e["quantization"].update({
            "kind": "mlx_mxfp4_mxfp8", "packed_data_dtype": "uint32", "packed_layout": "mlx_array_native_v1",
            "scale_dtype": "uint8", "scale_layout": "per_block", "block_size_elements": 32,
            "alignment_bytes": None, "padding_rule": "none",
            "unquantized_exceptions": list(quant.get("unquantized_exceptions") or []),
            "per_layer_exceptions": list(quant.get("per_layer_exceptions") or []),
        })
        return doc

    def ds_challenge(facts, identity, **kw):
        kw.setdefault("challenge_id", CHALLENGE_ID)
        kw["fixed_proposal_depth"] = depth
        return challenge(facts, identity, **kw)

    def ds_projection(facts, identity, **kw):
        kw.setdefault("repo_id", TARGET[0])
        kw.setdefault("revision", TARGET[1])
        return projection(facts, identity, **kw)

    def ds_cb_entry(facts, identity, **kw):
        # The identity's cb_kernel_identifier names the generic paged-KV gather kernel; DeepSeek
        # attaches through its row-pool bridge, so the default kernel wins unless facts set one.
        identity = dict(identity, cb_kernel_identifier=None)
        return cb_entry(facts, identity, **kw)

    rr.inkling_tuple_input = ds_tuple_input
    rr.inkling_challenge_entry = ds_challenge
    rr.inkling_projection_entry = ds_projection
    rr.inkling_cb_policy_entry = ds_cb_entry


def main(argv: list[str]) -> int:
    depth, max_prompt, rest = 5, 32768, []
    it = iter(argv)
    for arg in it:
        if arg == "--depth":
            depth = int(next(it))
        elif arg == "--max-prompt-tokens":
            max_prompt = int(next(it))
        elif arg == "--profile" or arg.startswith("--profile="):
            raise SystemExit("--profile is fixed: this wrapper is the DeepSeek abliterated profile")
        else:
            rest.append(arg)
    if not 1 <= depth <= 5:
        raise SystemExit("--depth must be 1..5 (deepseek_v4_dspark_v1)")
    rebind(depth, max_prompt)
    return rr.main(["--profile", "inkling2", *rest])


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
