#!/usr/bin/env python3
"""Convert twenty official super-resolution checkpoints to fixed-tile Core ML packages.

Inputs are RGB tiles [1, 3, 128, 128], normalized to 0...1. Outputs stay tensors so
the iOS app can clamp and convert them without an implicit 0...255 conversion.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time

import requests
import torch
import coremltools as ct
from spandrel import ModelLoader

ROOT = Path(__file__).resolve().parents[1]
CACHE = ROOT / "models_cache"
OUTPUT = ROOT / "LumaMoonCamera" / "Resources" / "Models"
TILE = 128

MODELS = [
    {"id": "RFDN_AIM", "kind": "rfdn", "scale": 4, "url": "https://raw.githubusercontent.com/njulj/RFDN/master/trained_model/RFDN_AIM.pth", "repo": "https://github.com/njulj/RFDN.git"},
    {"id": "BSRNet_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/cszn/KAIR/releases/download/v1.0/BSRNet.pth"},
    {"id": "RealESRGAN_Compact", "kind": "spandrel", "scale": 4, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-x4v3.pth"},
    {"id": "RealESRGAN_x4plus", "kind": "spandrel", "scale": 4, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth"},
    {"id": "RealESRNet_x4plus", "kind": "spandrel", "scale": 4, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.1/RealESRNet_x4plus.pth"},
    {"id": "SwinIR_Lightweight_x2", "kind": "spandrel", "scale": 2, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/002_lightweightSR_DIV2K_s64w8_SwinIR-S_x2.pth"},
    {"id": "SwinIR_Real_x2", "kind": "spandrel", "scale": 2, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x2_GAN.pth"},
    {"id": "Swin2SR_Lightweight_x2", "kind": "spandrel", "scale": 2, "url": "https://github.com/mv-lab/swin2sr/releases/download/v0.0.1/Swin2SR_Lightweight_X2_64.pth"},
    {"id": "BSRGANx2", "kind": "spandrel", "scale": 2, "url": "https://github.com/cszn/KAIR/releases/download/v1.0/BSRGANx2.pth"},
    {"id": "SwiftSRGAN_x2", "kind": "spandrel", "scale": 2, "url": "https://github.com/Koushik0901/Swift-SRGAN/releases/download/v0.1/swift_srgan_2x.pth.tar"},
    {"id": "RealESRGAN_x2plus", "kind": "spandrel", "scale": 2, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.1/RealESRGAN_x2plus.pth"},
    {"id": "RealESRGAN_Anime6B_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth"},
    {"id": "RealESRGeneral_WDN_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/xinntao/Real-ESRGAN/releases/download/v0.2.5.0/realesr-general-wdn-x4v3.pth"},
    {"id": "SwinIR_Real_x4_GAN", "kind": "spandrel", "scale": 4, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x4_GAN.pth"},
    {"id": "SwinIR_Real_x4_PSNR", "kind": "spandrel", "scale": 4, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/003_realSR_BSRGAN_DFO_s64w8_SwinIR-M_x4_PSNR.pth"},
    {"id": "SwinIR_Classical_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/001_classicalSR_DF2K_s64w8_SwinIR-M_x4.pth"},
    {"id": "Swin2SR_Classical_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/mv-lab/swin2sr/releases/download/v0.0.1/Swin2SR_ClassicalSR_X4_64.pth"},
    {"id": "Swin2SR_Realworld_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/mv-lab/swin2sr/releases/download/v0.0.1/Swin2SR_RealworldSR_X4_64_BSRGAN_PSNR.pth"},
    {"id": "BSRGANx4", "kind": "spandrel", "scale": 4, "url": "https://github.com/cszn/KAIR/releases/download/v1.0/BSRGAN.pth"},
    {"id": "SwinIR_Lightweight_x4", "kind": "spandrel", "scale": 4, "url": "https://github.com/JingyunLiang/SwinIR/releases/download/v0.0/002_lightweightSR_DIV2K_s64w8_SwinIR-S_x4.pth"},
]

LICENSES = {
    "Real-ESRGAN-BSD-3-Clause.txt": "https://raw.githubusercontent.com/xinntao/Real-ESRGAN/master/LICENSE",
    "RFDN-MIT.txt": "https://raw.githubusercontent.com/njulj/RFDN/master/LICENSE",
    "SwinIR-Apache-2.0.txt": "https://raw.githubusercontent.com/JingyunLiang/SwinIR/main/LICENSE",
    "Swin2SR-Apache-2.0.txt": "https://raw.githubusercontent.com/mv-lab/swin2sr/main/LICENSE",
    "KAIR-MIT.txt": "https://raw.githubusercontent.com/cszn/KAIR/master/LICENSE",
    "Swift-SRGAN-CC0-1.0.txt": "https://raw.githubusercontent.com/Koushik0901/Swift-SRGAN/master/LICENSE",
    "Spandrel-MIT.txt": "https://raw.githubusercontent.com/chaiNNer-org/spandrel/main/LICENSE",
}


def download(url: str, destination: Path) -> str:
    destination.parent.mkdir(parents=True, exist_ok=True)
    if not destination.exists() or destination.stat().st_size < 100:
        for attempt in range(4):
            try:
                with requests.get(url, stream=True, timeout=(20, 180), allow_redirects=True) as response:
                    response.raise_for_status()
                    temporary = destination.with_suffix(destination.suffix + ".part")
                    with temporary.open("wb") as handle:
                        for chunk in response.iter_content(1024 * 1024):
                            if chunk:
                                handle.write(chunk)
                    if temporary.stat().st_size < 100:
                        raise RuntimeError(f"Downloaded file is unexpectedly small: {url}")
                    temporary.replace(destination)
                break
            except Exception:
                if attempt == 3:
                    raise
                time.sleep(3 * (attempt + 1))
    digest = hashlib.sha256()
    with destination.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def clone_repository(url: str, destination: Path) -> None:
    if (destination / ".git").exists():
        return
    subprocess.run(["git", "clone", "--depth", "1", url, str(destination)], check=True)


def load_custom_model(spec: dict, checkpoint: Path) -> torch.nn.Module:
    repository = CACHE / spec["kind"]
    clone_repository(spec["repo"], repository)
    sys.path.insert(0, str(repository))
    try:
        if spec["kind"] == "rfdn":
            from RFDN import RFDN
            model = RFDN()
        else:
            raise ValueError(f"Unsupported custom model kind: {spec['kind']}")
        state = torch.load(checkpoint, map_location="cpu", weights_only=True)
        if isinstance(state, dict):
            for key in ("params", "params_ema", "state_dict", "model"):
                if key in state and isinstance(state[key], dict):
                    state = state[key]
                    break
        cleaned = {key.removeprefix("module."): value for key, value in state.items()}
        model.load_state_dict(cleaned, strict=True)
        return model.eval()
    finally:
        sys.path.pop(0)


def freeze_swin_attention_masks(model: torch.nn.Module) -> int:
    """Precompute fixed-size masks so Core ML never traces in-place negative slices."""
    patched = 0
    for module in model.modules():
        if module.__class__.__name__ != "SwinTransformerBlock":
            continue
        module.input_resolution = (TILE, TILE)
        if module.shift_size > 0:
            module.attn_mask = module.calculate_mask((TILE, TILE))
        else:
            module.attn_mask = None
        patched += 1
    if patched:
        print(f"Precomputed fixed attention masks for {patched} Swin blocks", flush=True)
    return patched


def convert(spec: dict) -> dict:
    destination = OUTPUT / f"{spec['id']}.mlpackage"
    checkpoint = CACHE / f"{spec['id']}.pth"
    sha256 = download(spec["url"], checkpoint)
    precision_name = "float32" if spec["id"] in {"SwinIR_Real_x2", "SwinIR_Real_x4_GAN", "SwinIR_Real_x4_PSNR", "SwinIR_Classical_x4"} else "float16"
    if destination.exists():
        print(f"Using cached {destination.name}", flush=True)
        return {**spec, "sha256": sha256, "precision": precision_name, "cached": True}

    print(f"Loading {spec['id']}", flush=True)
    if spec["kind"] == "spandrel":
        descriptor = ModelLoader().load_from_file(checkpoint)
        model = descriptor.model.eval()
    else:
        model = load_custom_model(spec, checkpoint)
    model = model.float().cpu().eval()
    example = torch.rand(1, 3, TILE, TILE, dtype=torch.float32)
    with torch.no_grad():
        is_swin = any(module.__class__.__name__ == "SwinTransformerBlock" for module in model.modules())
        reference = model(example) if is_swin else None
        if isinstance(reference, (tuple, list)):
            reference = reference[-1]
        freeze_swin_attention_masks(model)
        output = model(example)
        if isinstance(output, (tuple, list)):
            output = output[-1]
        if reference is not None:
            torch.testing.assert_close(output, reference, rtol=1e-4, atol=1e-5)
        if not isinstance(output, torch.Tensor) or output.ndim != 4:
            raise RuntimeError(f"Unexpected output from {spec['id']}: {type(output)}")
        actual_scale = output.shape[-1] // TILE
        if output.shape[-2] != TILE * spec["scale"] or actual_scale != spec["scale"]:
            raise RuntimeError(f"{spec['id']} scale mismatch: input {example.shape}, output {output.shape}")
        print(f"Tracing {spec['id']}: {tuple(example.shape)} -> {tuple(output.shape)}", flush=True)
        traced = torch.jit.trace(model, example, strict=False)

    image_input = ct.ImageType(name="input", shape=(1, 3, TILE, TILE), scale=1.0 / 255.0, color_layout=ct.colorlayout.RGB)
    converted = ct.convert(
        traced,
        inputs=[image_input],
        outputs=None,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT32 if precision_name == "float32" else ct.precision.FLOAT16,
        compute_units=ct.ComputeUnit.ALL,
    )
    converted.author = "LumaMoonCamera build pipeline; source linked in MODEL_SOURCES.md"
    converted.short_description = f"{spec['id']} {spec['scale']}x super resolution, 128px RGB tile"
    converted.version = "1.0"
    converted.input_description["input"] = "RGB 128x128 tile, normalized by Core ML to 0...1"
    destination.parent.mkdir(parents=True, exist_ok=True)
    converted.save(str(destination))
    print(f"Saved {destination.name}", flush=True)
    del traced, converted, model
    return {**spec, "sha256": sha256, "precision": precision_name, "cached": False}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--only", nargs="*", default=[])
    args = parser.parse_args()
    selected = [m for m in MODELS if not args.only or m["id"] in args.only]
    if not selected:
        raise SystemExit("No matching models")
    torch.set_num_threads(max(1, min(4, os.cpu_count() or 2)))
    report = []
    errors = {}
    report_path = ROOT / "artifacts" / "model-report.json"
    report_path.parent.mkdir(parents=True, exist_ok=True)
    for spec in selected:
        try:
            report.append(convert(spec))
            report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
        except Exception as error:
            errors[spec["id"]] = f"{type(error).__name__}: {error}"
            print(f"ERROR converting {spec['id']}: {errors[spec['id']]}", flush=True)
    for filename, url in LICENSES.items():
        target = ROOT / "LumaMoonCamera" / "Resources" / "Licenses" / filename
        download(url, target)
    if not args.only:
        missing = [m["id"] for m in MODELS if not (OUTPUT / f"{m['id']}.mlpackage").exists()]
        if missing:
            errors["missing"] = ", ".join(missing)
    if errors:
        (ROOT / "artifacts" / "model-errors.json").write_text(json.dumps(errors, indent=2, ensure_ascii=False), encoding="utf-8")
        raise RuntimeError(f"Model conversion failures: {errors}")
    report_path.write_text(json.dumps(report, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"Converted/verified {len(report)} model(s); report: {report_path}", flush=True)


if __name__ == "__main__":
    main()
