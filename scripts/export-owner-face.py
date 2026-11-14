#!/usr/bin/env python3
"""Exports the pinned EdgeFace-XS owner encoder, never a personal face template.

Development dependencies: torch==2.4.1, torchvision==0.19.1, timm==0.6.13,
coremltools==8.3.0, numpy==1.26.4, huggingface-hub==0.25.2, pillow==11.3.0.
Python and PyTorch are not shipped. The official weight model card declares
CC BY-NC-SA 4.0; this export does not grant commercial rights.
"""

from __future__ import annotations

import argparse
from collections.abc import Mapping
from dataclasses import asdict, dataclass
import hashlib
import importlib.metadata
import importlib.util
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
    """Pins public sources, numerical gates and bounded synthetic validation."""

    repository_commit: str = "ba955538e06a03249ce4f6a3217a1031b44b631f"
    weights_commit: str = "735c1b59bdc798260e56f12533fddfe8a8c4c568"
    architecture: str = "edgeface_xs_gamma_06"
    checkpoint_name: str = "edgeface_xs_gamma_06.pt"
    model_version: str = "edgeface-xs-gamma-06-v1"
    input_shape: tuple[int, ...] = (1, 3, 112, 112)
    output_shape: tuple[int, ...] = (1, 512)
    parameter_count: int = 1_770_492
    minimum_cosine_fp32: float = 0.999999
    minimum_cosine_fp16: float = 0.99999
    maximum_unit_error_fp32: float = 1e-5
    maximum_unit_error_fp16: float = 1e-3
    random_case_count: int = 4
    timing_iterations: int = 20
    warmup_iterations: int = 3
    torch_threads: int = 2
    random_seed: int = 20261114
    maximum_source_bytes: int = 16 * 1024 * 1024
    network_timeout_seconds: int = 30


CONFIGURATION = ExportConfiguration()
EXPECTED_HASHES = {
    "backbones/__init__.py": "f5b480e7bfa19214cc27b5fa092d2948dda444c9c3ea9edec726c02ea1f7884a",
    "backbones/timmfr.py": "5f2cec2f38c7f9c320abf12df86d7f46727e08c24e678cf668345473e5a40f12",
    "EdgeFace-CODE-LICENSE": "4f4e20d9a69d2faf02a3624c6f37546e1f026a391e33097b24368e7d8d7476c4",
    CONFIGURATION.checkpoint_name: "5ae7504cd9aee0a5d52c2115fd2eb66b0985dd1730f40134b5854e0cb658ce16",
    "EdgeFace-MODEL-CARD.md": "2e0dbd37c37d8be452df24b932da993037b866cb1cdce195b7614480ef15c17d",
    "EdgeFace-WEIGHTS-LICENSE": "e66c269d4819aaab34b49ef5220c4ddab6756f21bb5180761a4eb8561f2b7bbd",
}


def checkpoint(path: Path, value: object) -> None:
    """Atomically saves each non-personal stage before further work.

    Args:
        path: Development evidence or public provenance destination.
        value: JSON-compatible export evidence, never a personal image or vector.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    temporary.replace(path)


def source_urls() -> dict[str, str]:
    """Returns frozen code/model locations and the versioned CC legal code.

    Returns:
        Cache names paired with reviewed official upstream locations.
    """
    code = f"https://raw.githubusercontent.com/otroshi/edgeface/{CONFIGURATION.repository_commit}"
    weights = "https://huggingface.co/Idiap/EdgeFace-XS-GAMMA"
    return {
        "backbones/__init__.py": f"{code}/backbones/__init__.py",
        "backbones/timmfr.py": f"{code}/backbones/timmfr.py",
        "EdgeFace-CODE-LICENSE": f"{code}/LICENSE",
        CONFIGURATION.checkpoint_name:
            f"{weights}/resolve/{CONFIGURATION.weights_commit}/{CONFIGURATION.checkpoint_name}",
        "EdgeFace-MODEL-CARD.md": f"{weights}/raw/{CONFIGURATION.weights_commit}/README.md",
        "EdgeFace-WEIGHTS-LICENSE": "https://creativecommons.org/licenses/by-nc-sa/4.0/legalcode.txt",
    }


def fetch_sources(cache: Path, local_source: Path | None, offline: bool) -> dict[str, str]:
    """Copies pinned local sources or fetches their exact public equivalents.

    Args:
        cache: Isolated development cache, separate from application resources.
        local_source: Optional downloaded official checkout, read without mutation.
        offline: Whether missing sources must fail without a network request.

    Returns:
        Verified code, weight and license-source identities.

    Raises:
        ValueError: A source violates its frozen identity or bounded size.
        FileNotFoundError: Offline data has not been cached.
    """
    local_names = {
        "backbones/__init__.py": "backbones/__init__.py",
        "backbones/timmfr.py": "backbones/timmfr.py",
        "EdgeFace-CODE-LICENSE": "LICENSE",
        CONFIGURATION.checkpoint_name: f"checkpoints/{CONFIGURATION.checkpoint_name}",
    }
    hashes: dict[str, str] = {}
    for name, url in source_urls().items():
        destination = cache / name
        if destination.is_file():
            data = destination.read_bytes()
        elif local_source is not None and name in local_names:
            data = (local_source / local_names[name]).read_bytes()
        else:
            if offline:
                raise FileNotFoundError(f"Offline export requires cached source: {name}")
            with urlopen(Request(url, headers={"User-Agent": "MyType-owner-face-export"}),
                         timeout=CONFIGURATION.network_timeout_seconds) as response:
                data = response.read(CONFIGURATION.maximum_source_bytes + 1)
        if len(data) > CONFIGURATION.maximum_source_bytes:
            raise ValueError(f"Pinned source exceeds its bounded size: {name}")
        digest = hashlib.sha256(data).hexdigest()
        if digest != EXPECTED_HASHES[name]:
            raise ValueError(f"Pinned EdgeFace source digest mismatch: {name}")
        if not destination.exists():
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(data)
        hashes[name] = digest
    return hashes


class EdgeFaceGraph(nn.Module):
    """Accepts native raw RGB and applies official input normalization exactly once."""

    def __init__(self, backbone: nn.Module) -> None:
        """Retains the strictly loaded evaluation architecture.

        Args:
            backbone: EdgeFace-XS gamma-0.6 with a 512-dimensional output head.
        """
        super().__init__()
        self.backbone = backbone

    def forward(self, face_rgb: torch.Tensor) -> torch.Tensor:
        """Converts raw planar RGB to normalized model input.

        Args:
            face_rgb: Float32 tensor [1, 3, 112, 112] bounded to 0...255 by Swift.

        Returns:
            Unnormalized features with shape [1, 512].
        """
        return self.backbone(face_rgb / 127.5 - 1.0)


def load_graph(cache: Path) -> EdgeFaceGraph:
    """Imports isolated reviewed code and strictly matches every checkpoint tensor.

    Args:
        cache: Verified source and checkpoint cache.

    Returns:
        CPU evaluation graph with the exact pinned parameter count.

    Raises:
        ValueError: The checkpoint or architecture violates the frozen contract.
    """
    name = "_mytype_edgeface_export_backbones"
    directory = cache / "backbones"
    if name in sys.modules:
        raise ValueError("The EdgeFace export namespace is already initialized")
    specification = importlib.util.spec_from_file_location(
        name, directory / "__init__.py", submodule_search_locations=[str(directory)],
    )
    if specification is None or specification.loader is None:
        raise ValueError("The verified EdgeFace backbone cannot be imported")
    package = importlib.util.module_from_spec(specification)
    sys.modules[name] = package
    specification.loader.exec_module(package)
    model = package.get_model(CONFIGURATION.architecture)
    state = torch.load(cache / CONFIGURATION.checkpoint_name, map_location="cpu", weights_only=True)
    if not isinstance(state, Mapping) or not state or not all(
        isinstance(key, str) and isinstance(value, torch.Tensor) and torch.isfinite(value).all()
        for key, value in state.items()
    ):
        raise ValueError("EdgeFace-XS requires a finite tensor state dictionary")
    model.load_state_dict(state, strict=True)
    if sum(parameter.numel() for parameter in model.parameters()) != CONFIGURATION.parameter_count:
        raise ValueError("EdgeFace-XS architecture parameter count changed")
    return EdgeFaceGraph(model.cpu().eval()).cpu().eval()


def synthetic_cases() -> list[tuple[str, np.ndarray]]:
    """Creates byte-valued synthetic tensors without any image file or capture.

    Returns:
        Constants, a deterministic channel grid and bounded seeded random RGB.
    """
    shape = CONFIGURATION.input_shape
    cases = [
        ("black_rgb", np.zeros(shape, dtype=np.float32)),
        ("white_rgb", np.full(shape, 255, dtype=np.float32)),
        ("gray_rgb", np.full(shape, 128, dtype=np.float32)),
    ]
    yy, xx = np.indices(shape[-2:])
    cases.append(("channel_grid", np.stack((xx, yy, (xx * 3 + yy * 5) % 256)).astype(np.float32)[None]))
    rng = np.random.default_rng(CONFIGURATION.random_seed)
    for index in range(CONFIGURATION.random_case_count):
        cases.append((f"random_rgb_{index}", rng.integers(0, 256, shape, dtype=np.uint8).astype(np.float32)))
    return cases


def compare(reference: np.ndarray, actual: np.ndarray, precision: str) -> dict[str, float]:
    """Checks finite nonzero outputs and their normalized identity direction.

    Args:
        reference: Official PyTorch result for a generated input.
        actual: Trace or native result for the same input.
        precision: Either float32 or float16, selecting frozen numerical gates.

    Returns:
        Scalar raw error, normalized error, cosine similarity and vector norms.

    Raises:
        ValueError: Shapes, finite values, norms or numerical gates fail.
    """
    if reference.shape != CONFIGURATION.output_shape or actual.shape != CONFIGURATION.output_shape:
        raise ValueError(f"EdgeFace output shape changed: {reference.shape}, {actual.shape}")
    first, second = reference.astype(np.float64).ravel(), actual.astype(np.float64).ravel()
    if not np.isfinite(first).all() or not np.isfinite(second).all():
        raise ValueError("EdgeFace produced nonfinite output")
    first_norm, second_norm = float(np.linalg.norm(first)), float(np.linalg.norm(second))
    if min(first_norm, second_norm) <= np.finfo(np.float64).eps:
        raise ValueError("EdgeFace produced degenerate identity evidence")
    first_unit, second_unit = first / first_norm, second / second_norm
    cosine = float(np.clip(np.dot(first_unit, second_unit), -1, 1))
    unit_error = float(np.max(np.abs(first_unit - second_unit)))
    minimum_cosine = (CONFIGURATION.minimum_cosine_fp16 if precision == "float16"
                      else CONFIGURATION.minimum_cosine_fp32)
    maximum_error = (CONFIGURATION.maximum_unit_error_fp16 if precision == "float16"
                     else CONFIGURATION.maximum_unit_error_fp32)
    if cosine < minimum_cosine or unit_error > maximum_error:
        raise ValueError(f"EdgeFace {precision} parity failed: cosine={cosine}, maximum_unit_error={unit_error}")
    return {"maximum_absolute_error": float(np.max(np.abs(first - second))),
            "maximum_unit_error": unit_error, "cosine_similarity": cosine,
            "reference_norm": first_norm, "candidate_norm": second_norm}


def convert_graph(traced: torch.jit.ScriptModule, destination: Path, precision: str) -> ct.models.MLModel:
    """Exports a typed macOS14 MLProgram with explicit float32 native I/O.

    Args:
        traced: Validated fixed-shape trace, retained separately for reproducibility.
        destination: New development-only package path.
        precision: Internal weight and computation precision.

    Returns:
        Native CPU model ready for synthetic comparisons.
    """
    converted = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.CPU_ONLY,
        inputs=[ct.TensorType(name="face_rgb", shape=CONFIGURATION.input_shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
    )
    converted.short_description = "EdgeFace-XS gamma 0.6; aligned 112-square RGB to 512D identity features"
    converted.author = "Anjith George et al., Idiap Research Institute; Core ML export by MyType"
    converted.license = "Weights: CC BY-NC-SA 4.0; inference code: BSD-3-Clause; timm: Apache-2.0"
    converted.user_defined_metadata["model_version"] = CONFIGURATION.model_version
    converted.user_defined_metadata["upstream_commit"] = CONFIGURATION.repository_commit
    converted.user_defined_metadata["weight_revision"] = CONFIGURATION.weights_commit
    converted.user_defined_metadata["precision"] = precision
    converted.save(str(destination))
    specification = converted.get_spec()
    if specification.specificationVersion != 8 or specification.WhichOneof("Type") != "mlProgram":
        raise ValueError("EdgeFace must retain macOS14 MLProgram specification 8")
    return ct.models.MLModel(str(destination), compute_units=ct.ComputeUnit.CPU_ONLY)


def validate_model(candidate: ct.models.MLModel, cases: list[tuple[str, np.ndarray]],
                   references: list[np.ndarray], precision: str, directory: Path) -> list[dict[str, object]]:
    """Checkpoints each native synthetic result before continuing.

    Args:
        candidate: Native Core ML precision candidate.
        cases: Generated RGB tensors, never a person's image.
        references: Official PyTorch results for those exact tensors.
        precision: Numerical acceptance gate.
        directory: Development evidence directory.

    Returns:
        Scalar consistency results for all cases.
    """
    checks = []
    for (name, data), reference in zip(cases, references, strict=True):
        output = candidate.predict({"face_rgb": data})["embedding"]
        try:
            check = {"name": name, **compare(reference, output, precision)}
        except ValueError as error:
            raise ValueError(f"Native {precision} synthetic case {name}: {error}") from error
        checks.append(check)
        checkpoint(directory / "checkpoints" / f"{name}-{precision}.json", check)
    return checks


def measure_latency(candidate: ct.models.MLModel, data: np.ndarray) -> dict[str, float | int]:
    """Measures bounded warm CPU inference without claiming recognition accuracy.

    Args:
        candidate: Validated native model.
        data: One constant generated RGB tensor.

    Returns:
        Iteration count and latency summary in milliseconds.
    """
    for _ in range(CONFIGURATION.warmup_iterations):
        candidate.predict({"face_rgb": data})
    timings = []
    for _ in range(CONFIGURATION.timing_iterations):
        started = time.perf_counter()
        candidate.predict({"face_rgb": data})
        timings.append((time.perf_counter() - started) * 1000)
    return {"iterations": len(timings), "median": statistics.median(timings),
            "minimum": min(timings), "maximum": max(timings)}


def publish_resources(staged: Path, output: Path, replace_existing: bool, directory: Path) -> None:
    """Replaces verified owner resources while retaining their complete rollback copy.

    Args:
        staged: Verified model, notices and public provenance in a new directory.
        output: Desired model path within a dedicated owner resource directory.
        replace_existing: Whether explicit backed-up replacement is authorized.
        directory: Development directory retaining previous resources.

    Raises:
        FileExistsError: Replacement or overwriting an older backup is not authorized.
        ValueError: The destination contains files outside the owner resource contract.
    """
    resources = output.parent
    backup = directory / "previous-owner-face-resources"
    if resources.exists():
        if not replace_existing:
            raise FileExistsError("Use --replace-existing for a backed-up owner-resource replacement")
        if backup.exists():
            raise FileExistsError("Refusing to overwrite an earlier owner-resource rollback copy")
        allowed = {output.name, "source.json", "SFace-LICENSE",
                   "EdgeFace-CODE-LICENSE", "EdgeFace-WEIGHTS-LICENSE"}
        unexpected = sorted(path.name for path in resources.iterdir() if path.name not in allowed)
        if unexpected:
            raise ValueError(f"Refusing to move unrelated files in the owner resource directory: {unexpected}")
        resources.replace(backup)
    try:
        resources.parent.mkdir(parents=True, exist_ok=True)
        staged.replace(resources)
    except Exception:
        if backup.exists() and not resources.exists():
            backup.replace(resources)
        raise


def main() -> None:
    """Exports only EdgeFace-XS and checkpoints all synthetic validation stages."""
    repository = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=repository / ".build/edgeface-xs-export/upstream")
    parser.add_argument("--source-directory", type=Path, help="Read an existing official EdgeFace checkout")
    parser.add_argument("--output", type=Path, default=repository / "Type4Me/Resources/OwnerFace/OwnerFace.mlpackage")
    parser.add_argument("--report", type=Path, default=repository / ".build/edgeface-xs-export/verification.json")
    parser.add_argument("--swift-reference", type=Path,
                        default=repository / ".build/edgeface-xs-export/swift-reference.json")
    parser.add_argument("--precision", choices=("auto", "float16", "float32"), default="auto")
    parser.add_argument("--replace-existing", action="store_true", help="Retain old resources for rollback")
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    for field in ("cache", "output", "report", "source_directory", "swift_reference"):
        value = getattr(args, field)
        if value is not None:
            setattr(args, field, value.resolve())
    if args.output.name != "OwnerFace.mlpackage":
        raise ValueError("The native owner resource must be named OwnerFace.mlpackage")
    if args.output.parent.exists() and not args.replace_existing:
        raise FileExistsError("Existing owner resources require explicit --replace-existing")
    trace_path = args.report.parent / "edgeface-xs-trace.pt"
    if args.report.exists() or trace_path.exists():
        raise FileExistsError("Use a fresh --report directory to preserve previous export evidence")
    progress_path = args.report.with_name("progress.json")
    progress: dict[str, object] = {"stage": "starting", "model_version": CONFIGURATION.model_version}
    checkpoint(args.report.with_name("configuration.json"), asdict(CONFIGURATION))
    try:
        hashes = fetch_sources(args.cache, args.source_directory, args.offline)
        progress.update(stage="public_sources_verified", source_sha256=hashes)
        checkpoint(progress_path, progress)
        torch.set_num_threads(CONFIGURATION.torch_threads)
        versions = {name: importlib.metadata.version(name) for name in
                    ("torch", "torchvision", "timm", "coremltools", "numpy", "pillow", "huggingface-hub")}
        if versions["timm"] != "0.6.13":
            raise ValueError("This frozen architecture requires timm 0.6.13")
        graph = load_graph(args.cache)
        cases = synthetic_cases()
        with torch.inference_mode():
            references = [graph(torch.from_numpy(data)).numpy() for _, data in cases]
        for (name, _), reference in zip(cases, references, strict=True):
            checkpoint(args.report.parent / "checkpoints" / f"{name}-pytorch.json",
                       compare(reference, reference, "float32"))
        checkpoint(args.swift_reference, {
            "model_version": CONFIGURATION.model_version, "synthetic_only": True,
            "input_shape": CONFIGURATION.input_shape,
            "cases": [{"name": name, "pixel_value": float(data.flat[0]),
                       "embedding": reference.ravel().tolist()}
                      for (name, data), reference in list(zip(cases, references, strict=True))[:3]],
        })
        traced = torch.jit.trace(graph, torch.from_numpy(cases[0][1]), strict=True)
        traced.save(str(trace_path))
        for (name, data), reference in zip(cases, references, strict=True):
            with torch.inference_mode():
                actual = traced(torch.from_numpy(data)).numpy()
            checkpoint(args.report.parent / "checkpoints" / f"{name}-trace.json",
                       compare(reference, actual, "float32"))
        native_cases = []
        for (name, _), reference in list(zip(cases, references, strict=True))[:4]:
            vector = reference.astype(np.float64).ravel()
            native_cases.append({"name": name, "reference_unit_embedding": (vector / np.linalg.norm(vector)).tolist()})
        checkpoint(args.report.with_name("native-synthetic-fixtures.json"), {
            "synthetic_only": True, "input_shape": CONFIGURATION.input_shape,
            "grid_rule": "R=x, G=y, B=(3*x+5*y)%256, x/y=0...111, planar RGB",
            "cases": native_cases,
        })
        progress.update(stage="strict_weights_and_trace_verified", parameter_count=CONFIGURATION.parameter_count)
        checkpoint(progress_path, progress)
        fp32_path = args.report.parent / "OwnerFace-float32.mlpackage"
        fp32 = convert_graph(traced, fp32_path, "float32")
        checks = {"float32": validate_model(fp32, cases, references, "float32", args.report.parent)}
        selected_model, selected_path, precision = fp32, fp32_path, "float32"
        progress.update(stage="float32_native_verified")
        checkpoint(progress_path, progress)
        fp16_failure = None
        if args.precision != "float32":
            try:
                fp16_path = args.report.parent / "OwnerFace-float16.mlpackage"
                fp16 = convert_graph(traced, fp16_path, "float16")
                checks["float16"] = validate_model(fp16, cases, references, "float16", args.report.parent)
                selected_model, selected_path, precision = fp16, fp16_path, "float16"
            except Exception as error:
                fp16_failure = {"type": type(error).__name__, "reason": str(error)}
                checkpoint(args.report.with_name("float16-failure.json"), fp16_failure)
                if args.precision == "float16":
                    raise
        progress.update(stage="precision_selected", precision=precision, float16_failure=fp16_failure)
        checkpoint(progress_path, progress)
        report = {
            "model": "EdgeFace-XS gamma 0.6", "model_version": CONFIGURATION.model_version,
            "upstream_repository": "https://github.com/otroshi/edgeface",
            "upstream_commit": CONFIGURATION.repository_commit,
            "upstream_checkpoint": CONFIGURATION.checkpoint_name,
            "weight_repository": "https://huggingface.co/Idiap/EdgeFace-XS-GAMMA",
            "weight_revision": CONFIGURATION.weights_commit, "source_sha256": hashes,
            "licensing": {
                "inference_code": "BSD-3-Clause", "timm_code": "Apache-2.0",
                "pretrained_weights": "CC BY-NC-SA 4.0",
                "weight_license_source": source_urls()["EdgeFace-MODEL-CARD.md"],
                "weight_license_declaration": "EdgeFace is released under CC BY-NC-SA 4.0",
                "copyright": "2024 Anjith George, Christophe Ecabert, Hatef Otroshi Shahreza, Ketan Kotwal, Sebastien Marcel; Idiap Research Institute",
                "commercial_weight_rights_confirmed": False,
                "scope": "Personal local noncommercial evaluation; commercial weight rights are not inferred from the code license",
            },
            "input": {
                "name": "face_rgb", "shape": CONFIGURATION.input_shape, "dtype": "float32",
                "range": [0, 255], "channel_order": "RGB", "normalization_inside_model": "pixel / 127.5 - 1.0",
                "alignment": "orientation-preserving five-landmark similarity; bilinear; black border",
                "reference_landmarks": [[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366],
                                        [41.5493, 92.3655], [70.7299, 92.2041]],
                "swift_landmark_provider": "Vision; point quality is not validated by synthetic conversion",
            },
            "output": {"name": "embedding", "shape": CONFIGURATION.output_shape,
                       "dtype": "float32", "normalization_in_swift": "L2 unit norm"},
            "minimum_macos": "14.0", "specification_version": 8, "precision": precision,
            "parameter_count": CONFIGURATION.parameter_count,
            "model_package_bytes": sum(path.stat().st_size for path in selected_path.rglob("*") if path.is_file()),
            "verification": {
                "cases": checks, "float16_failure": fp16_failure,
                "latency_ms_cpu_only": measure_latency(selected_model, cases[2][1]),
                "real_face_accuracy_tested": False, "vision_landmark_alignment_accuracy_tested": False,
                "camera_opened": False, "personal_features_read_or_saved": False,
                "numeric_gates": {"minimum_cosine_fp32": CONFIGURATION.minimum_cosine_fp32,
                                  "minimum_cosine_fp16": CONFIGURATION.minimum_cosine_fp16,
                                  "maximum_unit_error_fp32": CONFIGURATION.maximum_unit_error_fp32,
                                  "maximum_unit_error_fp16": CONFIGURATION.maximum_unit_error_fp16},
            },
            "versions": versions,
        }
        staged = args.report.parent / "verified-owner-face-resources"
        staged.mkdir()
        shutil.copytree(selected_path, staged / args.output.name)
        timm_license = Path(importlib.metadata.distribution("timm").locate_file("timm-0.6.13.dist-info/LICENSE"))
        code_notice = (
            "EdgeFace inference code\nSource: " + source_urls()["EdgeFace-CODE-LICENSE"] + "\n\n"
            + (args.cache / "EdgeFace-CODE-LICENSE").read_text(encoding="utf-8")
            + "\n\nThe timm EdgeNeXt implementation used during conversion\n"
            + "Source: https://github.com/huggingface/pytorch-image-models/tree/v0.6.13\n\n"
            + timm_license.read_text(encoding="utf-8")
        )
        (staged / "EdgeFace-CODE-LICENSE").write_text(code_notice, encoding="utf-8")
        shutil.copyfile(args.cache / "EdgeFace-WEIGHTS-LICENSE", staged / "EdgeFace-WEIGHTS-LICENSE")
        checkpoint(staged / "source.json", report)
        checkpoint(args.report, report)
        publish_resources(staged, args.output, args.replace_existing, args.report.parent)
        progress.update(stage="verified_export_complete", precision=precision)
        checkpoint(progress_path, progress)
        print(json.dumps({"model_version": CONFIGURATION.model_version, "precision": precision,
                          "model_package_bytes": report["model_package_bytes"],
                          "latency_ms_cpu_only": report["verification"]["latency_ms_cpu_only"]}, indent=2))
    except Exception as error:
        progress.update(stage="failed", failure_type=type(error).__name__, failure_reason=str(error))
        checkpoint(progress_path, progress)
        raise


if __name__ == "__main__":
    main()
