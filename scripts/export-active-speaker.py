#!/usr/bin/env python3
"""Exports pinned LR-ASD weights to a self-contained macOS 14 Core ML model.

Development dependencies: torch==2.4.1, coremltools==8.3.0, numpy. Python and
upstream source files are used only for conversion, never shipped in MyType.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import importlib
import json
from pathlib import Path
import shutil
import statistics
import sys
import time
from urllib.request import Request, urlopen

import coremltools as ct
import numpy as np
import torch
from torch import nn


@dataclass(frozen=True)
class ExportConfiguration:
    """Pinned upstream and fixed inference contract for the initial native port."""

    commit: str = "1b6dcd2d8fc2895683de6508ec6294ec47d388ca"
    repository: str = "https://github.com/Junhua-Liao/LR-ASD"
    checkpoint: str = "weight/finetuning_TalkSet.model"
    audio_shape: tuple[int, ...] = (1, 100, 13)
    video_shape: tuple[int, ...] = (1, 25, 112, 112)
    hidden_features: int = 128
    maximum_absolute_error: float = 2e-4
    warmup_iterations: int = 2
    timing_iterations: int = 10
    torch_threads: int = 2


CONFIGURATION = ExportConfiguration()
UPSTREAM_FILES = (
    "model/Model.py", "model/Encoder.py", "model/Classifier.py", "loss.py",
    "LICENSE", "README.md", CONFIGURATION.checkpoint,
)
EXPECTED_SHA256 = {
    "model/Model.py": "7c2225fd03b4de081d2b01463d626371b4c344d72d990daaa47f9e5a2abe6682",
    "model/Encoder.py": "4d3b03584c6329b5710488cd35192e41ea42e48eb3d5a91afe81a1bedecfe493",
    "model/Classifier.py": "76d6e0c24a30c216482acc66bc2447b9f3cc86649a842b0c2ae36a646912e0b9",
    "loss.py": "155200fa5b19dc2405ff5f46c2028db6d3f111e8a3b04d5161af961ec80599aa",
    "LICENSE": "1ea9714e15424fb28d551675751172ba635b45c9d137a203a9988937e8215931",
    "README.md": "5ddfb17b1f855c39151d73579cac2e50b311a72eb68c223a414efa3f3ba4ec22",
    "weight/finetuning_TalkSet.model": "6b4ef53694e874e96cf630198dc479c78aebb3993bbf166aee3d926dfe7d9342",
}


def download_upstream(cache: Path) -> dict[str, str]:
    """Fetches exact reviewed upstream files and records their content identities.

    Args:
        cache: Dedicated development-only directory for upstream source and weights.

    Returns:
        SHA-256 identities used to freeze the redistributed model's supply chain.
    """
    hashes = {}
    for relative in UPSTREAM_FILES:
        destination = cache / relative
        if not destination.exists():
            url = f"https://raw.githubusercontent.com/Junhua-Liao/LR-ASD/{CONFIGURATION.commit}/{relative}"
            request = Request(url, headers={"User-Agent": "MyType-active-speaker-export"})
            with urlopen(request, timeout=60) as response:
                data = response.read()
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
        hashes[relative] = hashlib.sha256(destination.read_bytes()).hexdigest()
        if hashes[relative] != EXPECTED_SHA256[relative]:
            raise ValueError(f"Pinned upstream content identity mismatch: {relative}")
    license_text = (cache / "LICENSE").read_text()
    if not license_text.startswith("MIT License") or "Copyright (c) 2025 Liao Junhua" not in license_text:
        raise ValueError("Pinned upstream license does not match the reviewed MIT notice")
    return hashes


class InferenceModel(nn.Module):
    """Keeps both pretrained classification heads in the exported inference graph."""

    def __init__(self, backbone: nn.Module) -> None:
        super().__init__()
        self.backbone = backbone
        self.av_head = nn.Linear(CONFIGURATION.hidden_features, 2)
        self.visual_head = nn.Linear(CONFIGURATION.hidden_features, 2)

    def forward(self, audio_features: torch.Tensor, face_frames: torch.Tensor):
        """Returns class-one probabilities for every aligned video frame.

        Args:
            audio_features: Float32 MFCC tensor with shape [1, 100, 13].
            face_frames: Raw grayscale pixels, 0...255, with shape [1, 25, 112, 112].

        Returns:
            Audio-visual and visual-only speaking probabilities, each shape [25].
        """
        audio = self.backbone.forward_audio_frontend(audio_features)
        visual = self.backbone.forward_visual_frontend(face_frames)
        fused = self.backbone.forward_audio_visual_backend(audio, visual)
        visual = self.backbone.forward_visual_backend(visual)
        return (torch.softmax(self.av_head(fused), dim=-1)[:, 1],
                torch.softmax(self.visual_head(visual), dim=-1)[:, 1])


def load_model(cache: Path) -> InferenceModel:
    """Loads only tensor weights and validates every backbone and head parameter.

    Args:
        cache: Exact upstream source snapshot previously inspected for conversion.

    Returns:
        A CPU evaluation model with strictly loaded pretrained classification heads.
    """
    sys.path.insert(0, str(cache))
    try:
        upstream = importlib.import_module("model.Model")
    finally:
        sys.path.pop(0)
    checkpoint = torch.load(cache / CONFIGURATION.checkpoint, map_location="cpu", weights_only=True)
    prefixes = {"model.", "lossAV.FC.", "lossV.FC."}
    if not isinstance(checkpoint, dict) or any(not key.startswith(tuple(prefixes)) for key in checkpoint):
        raise ValueError("Checkpoint contains unexpected state dictionary fields")
    model = InferenceModel(upstream.ASD_Model())
    for prefix, module in [("model.", model.backbone), ("lossAV.FC.", model.av_head),
                           ("lossV.FC.", model.visual_head)]:
        state = {key[len(prefix):]: value for key, value in checkpoint.items() if key.startswith(prefix)}
        module.load_state_dict(state, strict=True)
    for value in checkpoint.values():
        if value.is_floating_point() and not bool(torch.isfinite(value).all()):
            raise ValueError("Checkpoint contains nonfinite weights")
    model = model.cpu().eval()
    reference_audio = torch.randn(CONFIGURATION.audio_shape)
    reference_faces = torch.rand(CONFIGURATION.video_shape) * 255
    with torch.no_grad():
        upstream_outputs = model(reference_audio, reference_faces)
    # Upstream applies an unbatched MaxPool3d to four-dimensional audio features.
    # A spatial MaxPool2d is identical because the omitted axis has kernel/stride 1,
    # and avoids a Core ML frontend that assumes every MaxPool3d input is rank 5.
    for name, channels, frames in [("pool1", 32, 100), ("pool2", 64, 50)]:
        original = getattr(model.backbone.audioEncoder, name)
        replacement = nn.MaxPool2d(kernel_size=(1, 3), stride=(1, 2), padding=(0, 1))
        probe = torch.randn(1, channels, 13, frames)
        if not torch.equal(original(probe), replacement(probe)):
            raise ValueError(f"Audio pooling export adapter is not equivalent: {name}")
        setattr(model.backbone.audioEncoder, name, replacement)
    with torch.no_grad():
        adapted_outputs = model(reference_audio, reference_faces)
    adapter_error = max(float(torch.max(torch.abs(before - after)))
                        for before, after in zip(upstream_outputs, adapted_outputs))
    if adapter_error != 0:
        raise ValueError(f"Full-model audio pooling adapter changed inference: {adapter_error}")
    model.pool_adapter_maximum_absolute_error = adapter_error
    return model


def numerical_cases() -> list[tuple[str, np.ndarray, np.ndarray]]:
    """Builds synthetic conversion checks without claiming real-world ASD accuracy.

    Returns:
        Distinct deterministic audio/video tensors with known shapes and ranges.
    """
    rng = np.random.default_rng(20261029)
    random_audio = rng.normal(0, 5, CONFIGURATION.audio_shape).astype(np.float32)
    random_faces = rng.uniform(0, 255, CONFIGURATION.video_shape).astype(np.float32)
    still_face = np.repeat(random_faces[:, :1], CONFIGURATION.video_shape[1], axis=1)
    return [
        ("random_audio_and_frames", random_audio, random_faces),
        ("synthetic_still_frame_unrelated_audio", random_audio * 2, still_face),
        ("zero_audio_uniform_frame", np.zeros_like(random_audio), np.full_like(random_faces, 128)),
    ]


def verify_model(model: InferenceModel, compiled: ct.models.MLModel) -> dict:
    """Checks output shape, numeric parity and local CPU inference timing.

    Args:
        model: Strictly loaded upstream PyTorch reference on CPU.
        compiled: Converted Core ML model loaded with CPU_ONLY for reproducibility.

    Returns:
        Synthetic parity and latency measurements, never an accuracy claim.
    """
    cases = []
    for name, audio, faces in numerical_cases():
        with torch.no_grad():
            reference = model(torch.from_numpy(audio), torch.from_numpy(faces))
        prediction = compiled.predict({"audio_features": audio, "face_frames": faces})
        errors = {}
        for key, expected in zip(("av_speaking", "visual_speaking"), reference):
            actual = np.asarray(prediction[key])
            expected = expected.numpy()
            if actual.shape != (25,) or not np.isfinite(actual).all():
                raise ValueError(f"Invalid Core ML output {key}: shape={actual.shape}")
            maximum_error = float(np.max(np.abs(actual - expected)))
            if maximum_error > CONFIGURATION.maximum_absolute_error:
                raise ValueError(f"Core ML parity failure for {name}/{key}: {maximum_error}")
            errors[key] = maximum_error
        cases.append({"name": name, "maximum_absolute_error": errors})
    _, audio, faces = numerical_cases()[0]
    inputs = {"audio_features": audio, "face_frames": faces}
    for _ in range(CONFIGURATION.warmup_iterations):
        compiled.predict(inputs)
    timings = []
    for _ in range(CONFIGURATION.timing_iterations):
        started = time.perf_counter()
        compiled.predict(inputs)
        timings.append((time.perf_counter() - started) * 1000)
    return {"cases": cases, "pool_adapter_maximum_absolute_error": model.pool_adapter_maximum_absolute_error,
        "latency_ms_cpu_only": {
        "iterations": len(timings), "median": statistics.median(timings),
        "minimum": min(timings), "maximum": max(timings)},
        "real_face_or_live_audio_accuracy_tested": False}


def main() -> None:
    """Parses output paths, converts the pinned model, then verifies before shipping."""
    repository = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=repository / ".build/active-speaker-export/upstream")
    parser.add_argument("--output", type=Path, default=repository / "Type4Me/Resources/ActiveSpeaker/ActiveSpeaker.mlpackage")
    parser.add_argument("--report", type=Path, default=repository / ".build/active-speaker-export/verification.json")
    args = parser.parse_args()
    args.cache = args.cache.resolve()
    args.output = args.output.resolve()
    if args.output.exists():
        raise FileExistsError(f"Refusing to overwrite existing model: {args.output}")
    torch.set_num_threads(CONFIGURATION.torch_threads)
    hashes = download_upstream(args.cache)
    model = load_model(args.cache)
    _, audio, faces = numerical_cases()[0]
    example = (torch.from_numpy(audio), torch.from_numpy(faces))
    traced = torch.jit.trace(model, example, strict=True)
    traced.save(str(args.cache.parent / "lr-asd-fixed-window.pt"))
    converted = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY,
        inputs=[ct.TensorType(name="audio_features", shape=CONFIGURATION.audio_shape, dtype=np.float32),
                ct.TensorType(name="face_frames", shape=CONFIGURATION.video_shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="av_speaking", dtype=np.float32),
                 ct.TensorType(name="visual_speaking", dtype=np.float32)])
    staged = args.cache.parent / "ActiveSpeaker-float32.mlpackage"
    converted.short_description = "LR-ASD fixed-window audio-visual active speaker classifier"
    converted.author = "Junhua Liao et al.; native export by MyType"
    converted.license = "MIT; see LR-ASD-LICENSE"
    converted.user_defined_metadata["upstream_commit"] = CONFIGURATION.commit
    converted.save(str(staged))
    verified = ct.models.MLModel(str(staged), compute_units=ct.ComputeUnit.CPU_ONLY)
    report = verify_model(model, verified)
    provenance = {"model": "LR-ASD", "upstream_repository": CONFIGURATION.repository,
        "upstream_commit": CONFIGURATION.commit, "upstream_checkpoint": CONFIGURATION.checkpoint,
        "license": "MIT", "source_sha256": hashes,
        "input_audio_features": {"shape": CONFIGURATION.audio_shape, "dtype": "float32",
            "sample_rate": 16000, "window_samples": 16240, "mfcc_frames": 100, "numcep": 13,
            "winlen": 0.025, "winstep": 0.01, "nfilt": 26, "nfft": 512, "preemph": 0.97,
            "ceplifter": 22, "appendEnergy": True, "winfunc": "rectangular", "lowfreq": 0, "highfreq": 8000},
        "input_face_frames": {"shape": CONFIGURATION.video_shape, "dtype": "float32", "range": [0, 255],
            "fps": 25, "grayscale": "0.299 R + 0.587 G + 0.114 B",
            "crop": "square side=0.7*max(faceWidth,faceHeight), center=(faceCenterX,faceCenterY+0.2*maxSide) in downward image coordinates",
            "normalization_inside_model": "(pixel / 255 - 0.4161) / 0.1688"},
        "outputs": {"av_speaking": [25], "visual_speaking": [25]},
        "output_semantics": "class-one softmax probabilities from pretrained lossAV.FC and lossV.FC",
        "minimum_macos": "14.0", "precision": "float32", "noncausal": True,
        "export_adapters": ["Equivalent 4D audio MaxPool3d(1,1,3) replaced with MaxPool2d(1,3); exact PyTorch equality checked"],
        "versions": {"torch": torch.__version__, "coremltools": ct.__version__, "numpy": np.__version__},
        "verification": report}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(staged, args.output)
    shutil.copyfile(args.cache / "LICENSE", args.output.parent / "LR-ASD-LICENSE")
    (args.output.parent / "source.json").write_text(json.dumps(provenance, indent=2) + "\n")
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(provenance, indent=2) + "\n")
    print(json.dumps({"output": str(args.output), "bytes": sum(p.stat().st_size for p in args.output.rglob("*") if p.is_file()),
                      "verification": report}, indent=2), flush=True)


if __name__ == "__main__":
    main()
