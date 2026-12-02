## Summary

This adds a reproducible, store-safe model pipeline for the Android and iOS apps. It converts permissively licensed models for Android (ONNX Runtime) and iOS (Core ML), checks the conversions against PyTorch, ships the licence notices, and adds a licence guard for store builds. It does not change the apps; the app integration PRs come next and consume these outputs (see "For the app PRs").

The models are not committed and not hosted by us. On the release build machine, `scripts/mobile_models/make_models.py all` downloads the pinned upstream weights, checks their SHA-256 (failing closed on any mismatch), converts them, verifies them and installs them into each app's gitignored model folder, following the MiDaS approach of #181.

- **Detector:** YOLOX-S, official Megvii release 0.1.1rc0, Apache-2.0 code and weights, COCO. The inference parts of the model code are vendored in `scripts/mobile_models/yolox_vendor/` (three files unchanged, two cut down to inference, `LICENSE` and `NOTICE` kept). The vendored model reproduces upstream's output bit for bit on synthetic weights.
- **Appearance embedder:** open_clip ViT-B-16 `laion2b_s34b_b88k`, image tower only, 512 values, L2-normalised. It is the ground's model id `open_clip:ViT-B-16:laion2b_s34b_b88k`, so there is no contract change. The ground's Hugging Face cache already holds a file with the same SHA-256 as the pin, so the ground uses these exact weights.
- **Faces:** no recogniser ships. `scripts/mobile_models/licence_guard.py` fails a build that carries YOLO (other than YOLOX), Ultralytics, InsightFace (SCRFD, ArcFace, buffalo packs and their inner files), MobileCLIP, OSNet, any output of `download_matching_models.sh`, or the model names the apps load today. It checks names and model metadata, in asset folders, `.app`/`.xcarchive` folders and APK/AAB/IPA archives (including nested ones).
- `scripts/export_clip_onnx.py` is unchanged apart from a header warning that it must not be used for store builds.
- `docs/mobile-models.md` covers what ships and why, the licence table, how to run `make_models.py all`, the preprocessing contracts, the measured parity, the follow-ups and the legal questions. `docs/licensing.md` and `docs/mobile-followups.md` point to it.

> **Legal flag (not legal advice).** FlightRisk is GPL-3.0-or-later. The FSF's position is that the Apple App Store's terms conflict with the GPL, so App Store distribution likely needs an additional permission under GPLv3 section 7 from every copyright holder. That is your decision; this PR does not settle it. The LAION model card also says that deployed uses are out of its intended scope and that surveillance uses always are. That is a statement of intent, not an MIT licence term, and it is listed in the doc's legal questions without reopening the model choice.

## Pinned upstream files

| File | Source | SHA-256 | Bytes |
|---|---|---|---|
| `yolox_s.pth` | `github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_s.pth` | `f55ded7181e1b0c13285c56e7790b8f0e8f8db590fe4edb37f0b7f345c913a30` | 72,089,125 |
| `open_clip_model.safetensors` | `huggingface.co/laion/CLIP-ViT-B-16-laion2B-s34B-b88K`, revision `7288da5a0d6f0b51c4a2b27c624837a9236d0112` | `3f25d29d3cc74e1d25d47e0593b4dd0864ced1e9b4d8e486a247ca4502f227f1` | 598,516,980 |
| `dog.jpg` (verify input only, no person) | YOLOX `assets/dog.jpg` at commit `6ddff4824372906469a7fae2dc3206c7aa4bbaee` | `5a9522051c3cec2bbd2f6323fccba32e8fbf3ddcc2b3e2fd46b04c720bc6f866` | 163,759 |

Tools (separate venv, `scripts/mobile_models/requirements.txt`): torch 2.7.0, torchvision 0.22.0, open_clip_torch 3.3.0 (the ground's version), onnx 1.18.0, onnxruntime 1.22.1, coremltools 9.0, numpy 2.3.5, safetensors 0.8.0, pillow 13.0.0, opencv-python-headless 5.1.0.95. torch 2.7.0 is the newest version coremltools 9.0 is tested with; numpy stays at 2.3.x because from 2.4 `int()` of a one-element array raises, which breaks coremltools 9.0's attention conversion.

## Outputs (run here on an M1 Max; kept out of git)

| Output | Platform | Variant | Size | Installed by default as |
|---|---|---|---|---|
| `yolox_s.onnx` | Android | fp32 | 36.0 MB | `yolox_s.onnx` (default) |
| `yolox_s_fp16.onnx` | Android | fp16, fp32 I/O | 18.1 MB | option `--android-detector fp16` |
| `clip_vit_b16_laion2b.onnx` | Android | fp32 | 345.0 MB | option `--android-embedder fp32` |
| `clip_vit_b16_laion2b_w8.onnx` | Android | int8 weights, fp32 arithmetic | 89.4 MB | `clip_vit_b16_laion2b.onnx` (default) |
| `clip_vit_b16_laion2b_int8.onnx` | Android | dynamic int8 | 96.6 MB | option `--android-embedder int8-dynamic` |
| `YOLOXs.mlpackage` | iOS | ML program fp16, iOS 17 | 18.1 MB | `YOLOXs.mlpackage` (default) |
| `CLIPViTB16LAION.mlpackage` | iOS | ML program fp16, iOS 17 | 172.6 MB | `CLIPViTB16LAION.mlpackage` (default) |
| `CLIPViTB16LAION8bit.mlpackage` | iOS | fp16, 8-bit k-means palettised | 86.5 MB | option `--ios-embedder palettized8` |

Installed here: Android 36.0 MB + 89.4 MB, iOS 18.1 MB + 172.6 MB, each folder with `mobile-models.json` and `model-notices.md`. `git status` stays clean after `all`.

All ONNX files are opset 17, IR version 8 (the apps' `onnxruntime-android` 1.18.0 reads them). The ONNX files were byte-identical across repeated conversions; the Core ML packages differ only in fresh manifest identifiers, so `install` checks digests against `verify.json`.

## Parity against PyTorch

Detector (score = objectness x class over all 8400 x 80; box diff over rows PyTorch scores >= 0.05; IoU of matched detections after NMS; 21 detections matched, none missing or extra on gated runs):

| Output | Run on | Max score diff | Max box diff | Min matched IoU | Tolerance |
|---|---|---|---|---|---|
| `yolox_s.onnx` | ORT CPU | 1.4e-5 | 0.001 px | 1.0000 | 1e-3 / 0.05 px / 0.999 |
| `yolox_s_fp16.onnx` | ORT CPU | 0.0056 | 0.66 px | 0.9891 | 0.02 / 2 px / 0.95 |
| `YOLOXs.mlpackage` | Core ML CPU+GPU (gate) | 0.0057 | 0.69 px | 0.9891 | 0.02 / 2 px / 0.95 |
| `YOLOXs.mlpackage` | Core ML all units / Neural Engine | 0.132 | 8.0 px | 0.9399 | recorded only |
| `YOLOXs.mlpackage` | Core ML CPU only | 0.073 | 8.1 px | 0.9504 | recorded only |

Embedder (cosine with PyTorch on 9 inputs; "sim diff" is the largest change in the similarity the ground would compute against a PyTorch target; the ground matches at 0.55):

| Output | Run on | Min cosine | Mean cosine | Max sim diff | Tolerance |
|---|---|---|---|---|---|
| `clip_vit_b16_laion2b.onnx` | ORT CPU | 1.000000 | 1.000000 | 2.3e-6 | 0.9999 / 0.001 |
| `clip_vit_b16_laion2b_w8.onnx` | ORT CPU | 0.999379 | 0.999716 | 0.0051 | 0.995 / 0.01 |
| `clip_vit_b16_laion2b_int8.onnx` | ORT CPU | 0.979960 | 0.991060 | 0.0469 | 0.97 / 0.06 |
| `CLIPViTB16LAION.mlpackage` | Core ML all units (gate) | 0.999661 | 0.999825 | 0.0047 | 0.99 / 0.02 |
| `CLIPViTB16LAION.mlpackage` | Core ML CPU+GPU | 0.999983 | 0.999996 | 0.0005 | recorded only |
| `CLIPViTB16LAION.mlpackage` | Core ML CPU only | 0.999431 | 0.999827 | 0.0086 | recorded only |
| `CLIPViTB16LAION8bit.mlpackage` | Core ML all units (gate) | 0.997993 | 0.999210 | 0.0150 | 0.99 / 0.03 |

Inputs: the three synthetic aerial fixtures in `tests/fixtures/aerial_tiny`, YOLOX's demo picture at full size and at 0.5, 0.25 and 0.12 scale (small objects, as from altitude), its dog and bicycle as crops for the embedder, and seeded synthetic pictures. No photograph of a person is used. The documented embedder preprocessing matches open_clip's tensors exactly (largest difference 0), and PyTorch YOLOX-S finds the demo picture's dog (0.913) and bicycle (0.954) with the documented BGR, 0..255 contract.

Two findings the app PRs need:

- **Run the iOS detector with `computeUnits = .cpuAndGPU`.** On the Neural Engine the fp16 detector's scores move by up to 0.13 and boxes by up to 8 px against PyTorch (worst on small objects); on CPU and GPU it matches as closely as the ONNX fp16 copy. The embedder is fine on every unit. `verify` gates the detector on CPU and GPU and records the other units.
- **Dynamic int8 is not good enough for matching.** ONNX Runtime's default dynamic quantisation drops the embedder's cosine to about 0.86, because the input of block 6's MLP output projection carries CLIP's outlier activations. With that one layer kept in fp32 the copy (still produced, as asked) reaches 0.980, but similarities can move by 0.047. A weight-only int8 copy (int8 weights with `DequantizeLinear`, fp32 arithmetic) is about the same size and moves similarities by at most 0.005, so it is the Android default.

## For the app PRs: preprocessing contracts

**Detector (YOLOX-S).** Input `images`, `[1, 3, 640, 640]`, float32, NCHW. Frame as 8-bit BGR. `r = min(640/h, 640/w)`; resize to `int(w*r)` x `int(h*r)` (truncated) bilinearly; place at the **top-left** of a 640 x 640 canvas filled with **114**; feed values **0..255**, no normalisation (the legacy flag does not apply to 0.1.1rc0). On iOS the Core ML input is a 640 x 640 BGR image; pass the letterboxed canvas. Output `detections`, **`[1, 8400, 85]`**: `cx, cy, w, h` in 640-input pixels (already decoded), objectness, 80 class scores (sigmoid applied). Score = **objectness x class score** (person: `row[4] * row[5]`). Divide boxes by `r` for frame pixels. Rows: stride 8 (80x80), 16 (40x40), 32 (20x20), row-major. NMS per class at IoU 0.45.

**Embedder (open_clip ViT-B-16 laion2b).** Input `input`, `[1, 3, 224, 224]`, float32, NCHW, **RGB**. Shortest side to **224, bicubic** (long side `int(224*long/short)`); **centre crop 224**, offsets `round((side-224)/2)` with halves to even; `(v/255 - mean) / std` with mean **(0.48145466, 0.4578275, 0.40821073)** and std **(0.26862954, 0.26130258, 0.27577711)**. Output `embedding`, `[1, 512]`, L2-normalised. This is the ground's path in `flightrisk/vision/reid.py` exactly. Send through `ReidEmbedding.toWire` with `ReidEmbedding.MODEL_ID`.

Installed names do not depend on the variant: Android `yolox_s.onnx` and `clip_vit_b16_laion2b.onnx`, iOS `YOLOXs.mlpackage` and `CLIPViTB16LAION.mlpackage`, plus `mobile-models.json` (files, digests, parity, contract) and `model-notices.md` (show it in full on the licences screen).

## How to run

```bash
python3.13 -m venv .venv-mobile-models
.venv-mobile-models/bin/pip install -r scripts/mobile_models/requirements.txt
.venv-mobile-models/bin/python scripts/mobile_models/make_models.py all
python3 scripts/mobile_models/licence_guard.py <built .aab / .apk / .xcarchive>
```

Here, `all` (with the downloads already in place, so `fetch` only re-checked them) took 4 min 23 s on an M1 Max, and a following `verify` passed again in 2 min 21 s with identical numbers. The first `fetch` downloaded about 670 MB.

## Tests

- `tests/test_mobile_models.py`, 149 tests: pins; fail-closed fetch and reads (flipped byte, wrong size, oversized, short and failed downloads, wrong file in place, checkpoint never unpickled unverified, `convert` refusing before loading); tool-version pins; `install` refusing missing, failed, unverified or changed outputs and forbidden files already in the app folders; the licence guard on names, folders, `.app` bundles, APK/AAB/IPA and nested archives, model metadata markers (including across read boundaries), missing paths and broken archives, every output of `download_matching_models.sh`, and every model name the app code loads; both preprocessing contracts against upstream YOLOX `preproc` and open_clip's transform (bit-exact); the vendored YOLOX against upstream's output, layout and byte-identical files; the docs and notices.
- FlightRisk venv (`~/work/flightRisk/venv/bin/python -m pytest tests/test_mobile_models.py`): 146 passed, 3 skipped (the conversion round trips, which need coremltools).
- Conversion venv (`--noconftest`, since the repo conftest needs the ground's dependencies): 149 passed, including the three conversion round trips.
- Full suite in the FlightRisk venv: **6333 passed, 9 skipped, 21 deselected, 0 failed** in 22 min 21 s. The known flake `test_n_edges_plan_and_retask_on_loopback` did not fire in this run.
- Also checked against a snapshot of this branch merged with the current `origin/main` (store-prep PRs #194 and #195): the new tests pass there too, apart from the `git check-ignore` test, which needs a git checkout.

## Follow-ups (in the doc)

D-FINE-N device benchmark; DINOv2 ViT-S/14 embedder (needs a contract change on both sides); HERIDAL fine-tune; loosening the 12% height / 0.8% area box filters in both `PersonDetector` files; Neural Engine accuracy for the detector; on-device speed and memory; the app PRs themselves (switch models, remove YOLO/InsightFace/MobileCLIP/OSNet paths, run the guard in Gradle and Xcode, show the notices, update the privacy disclosures).

🤖 Generated with [Claude Code](https://claude.com/claude-code)

https://claude.ai/code/session_01DCbh2FKWk2aarGds85Dtof
