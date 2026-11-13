#!/usr/bin/env python3
"""Exports pinned SFace weights to a native Core ML face-identity encoder.

Development-only dependencies: torch==2.4.1, coremltools==8.3.0,
onnx==1.17.0, onnxruntime==1.20.1, numpy==1.26.4. No Python runtime is shipped.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import hashlib
import json
from pathlib import Path
import shutil
import statistics
import time
from urllib.request import Request, urlopen

import coremltools as ct
import numpy as np
import onnx
import onnxruntime as ort
import torch
from torch import nn
from torch.nn import functional as functional


@dataclass(frozen=True)
class ExportConfiguration:
    """Frozen source, tensor contract and numerical acceptance criteria."""

    zoo_commit: str = "48b10fa505aeb51fbd127fc60a5c660040e823b7"
    opencv_commit: str = "0dd4bf367e491dc036a814559265caae4403208b"
    model_name: str = "face_recognition_sface_2021dec.onnx"
    model_version: str = "opencv-sface-2021dec-v1"
    input_shape: tuple[int, ...] = (1, 3, 112, 112)
    output_shape: tuple[int, ...] = (1, 128)
    maximum_absolute_error: float = 5e-4
    minimum_cosine_similarity: float = 0.999999
    timing_iterations: int = 20
    warmup_iterations: int = 3
    torch_threads: int = 2
    random_seed: int = 20261114


CONFIGURATION = ExportConfiguration()
EXPECTED_HASHES = {
    CONFIGURATION.model_name: "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79",
    "LICENSE": "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
    "README.md": "e090e126f3fb5c0b0b2d84ee644b17e42a70b2e45a90616814970b811e91d063",
    "face_recognize.cpp": "5d07da1d10ef03378e90aa4969b1bf9671bfdda1b27a0cfb7d5d5bf505e2e3c3",
}


def checkpoint(path: Path, value: object) -> None:
    """Atomically saves each completed export stage before more work begins.

    Args:
        path: Development evidence or provenance destination.
        value: JSON-compatible, non-personal export evidence.
    """
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(value, indent=2, allow_nan=False) + "\n")
    temporary.replace(path)


def fetch_sources(cache: Path, offline: bool) -> dict[str, str]:
    """Downloads only frozen, reviewed model resources and checks their identities.

    Args:
        cache: Isolated development cache, never an application resource directory.
        offline: Whether missing source files must fail without a network request.

    Returns:
        Verified source identities suitable for the packaged provenance record.
    """
    cache.mkdir(parents=True, exist_ok=True)
    base = f"opencv/opencv_zoo/{CONFIGURATION.zoo_commit}/models/face_recognition_sface"
    urls = {
        CONFIGURATION.model_name: f"https://media.githubusercontent.com/media/{base}/{CONFIGURATION.model_name}",
        "LICENSE": f"https://raw.githubusercontent.com/{base}/LICENSE",
        "README.md": f"https://raw.githubusercontent.com/{base}/README.md",
        "face_recognize.cpp": "https://raw.githubusercontent.com/opencv/opencv/"
        f"{CONFIGURATION.opencv_commit}/modules/objdetect/src/face_recognize.cpp",
    }
    hashes = {}
    for name, url in urls.items():
        destination = cache / name
        if not destination.exists():
            if offline:
                raise FileNotFoundError(f"Offline export requires {destination}")
            request = Request(url, headers={"User-Agent": "MyType-owner-face-export"})
            with urlopen(request, timeout=60) as response:
                data = response.read()
            destination.write_bytes(data)
        digest = hashlib.sha256(destination.read_bytes()).hexdigest()
        if digest != EXPECTED_HASHES[name]:
            raise ValueError(f"Pinned source digest mismatch: {name}")
        hashes[name] = digest
    return hashes


class SFaceGraph(nn.Module):
    """Exact evaluation adapter for this frozen, small ONNX operator vocabulary."""

    def __init__(self, source: Path) -> None:
        """Loads constant tensors and rejects unsupported operators before tracing.

        Args:
            source: Verified SFace ONNX file.
        """
        super().__init__()
        graph = onnx.load(source).graph
        allowed = {"Sub", "Mul", "Conv", "BatchNormalization", "PRelu", "Dropout", "Flatten", "Gemm"}
        self.nodes = []
        self.weight_names = {}
        for index, tensor in enumerate(graph.initializer):
            name = f"weight_{index}"
            array = onnx.numpy_helper.to_array(tensor).copy()
            if not np.isfinite(array).all():
                raise ValueError(f"Nonfinite weight: {tensor.name}")
            self.register_buffer(name, torch.from_numpy(array))
            self.weight_names[tensor.name] = name
        for node in graph.node:
            if node.op_type not in allowed or len(node.output) != 1:
                raise ValueError(f"Unsupported frozen graph operation: {node.op_type}")
            self.nodes.append((node.op_type, list(node.input), node.output[0], {
                attribute.name: onnx.helper.get_attribute_value(attribute) for attribute in node.attribute
            }))

    def forward(self, face_rgb: torch.Tensor) -> torch.Tensor:
        """Evaluates the original graph with RGB 0-to-255 inputs and raw embeddings.

        Args:
            face_rgb: Float32 tensor shaped [1, 3, 112, 112].

        Returns:
            Unnormalized face embedding shaped [1, 128].
        """
        values = {name: getattr(self, attribute) for name, attribute in self.weight_names.items()}
        values["data"] = face_rgb
        for operation, names, output, attributes in self.nodes:
            inputs = [values[name] for name in names]
            if operation == "Sub":
                result = inputs[0] - inputs[1]
            elif operation == "Mul":
                result = inputs[0] * inputs[1]
            elif operation == "Conv":
                pads = attributes["pads"]
                if pads[:2] != pads[2:]:
                    raise ValueError("Frozen SFace graph must use symmetric convolution padding")
                result = functional.conv2d(inputs[0], inputs[1],
                    inputs[2] if len(inputs) > 2 else None, stride=attributes["strides"],
                    padding=pads[:2], dilation=attributes["dilations"], groups=attributes["group"])
            elif operation == "BatchNormalization":
                result = functional.batch_norm(inputs[0], inputs[3], inputs[4], inputs[1], inputs[2],
                    training=False, eps=attributes["epsilon"])
            elif operation == "PRelu":
                result = functional.prelu(inputs[0], inputs[1].reshape(-1))
            elif operation == "Dropout":
                result = inputs[0]
            elif operation == "Flatten":
                if attributes.get("axis", 1) != 1:
                    raise ValueError("Unexpected flatten axis")
                result = inputs[0].flatten(start_dim=1)
            elif operation == "Gemm":
                if attributes != {"alpha": 1.0, "beta": 1.0, "transA": 0, "transB": 1}:
                    raise ValueError("Unexpected SFace fully-connected contract")
                result = functional.linear(inputs[0], inputs[1], inputs[2])
            else:
                raise ValueError(f"Unsupported operation: {operation}")
            values[output] = result
        return values["fc1"]


def compare(reference: np.ndarray, actual: np.ndarray) -> dict[str, float]:
    """Checks finite output shape, absolute error and identity-vector direction.

    Args:
        reference: Original ONNX Runtime output.
        actual: PyTorch or Core ML candidate output for the same tensor.

    Returns:
        Measured maximum error and cosine similarity.
    """
    if actual.shape != CONFIGURATION.output_shape or not np.isfinite(actual).all():
        raise ValueError(f"Invalid candidate embedding: {actual.shape}")
    error = float(np.max(np.abs(reference - actual)))
    cosine = float(np.dot(reference.ravel(), actual.ravel()) /
                   (np.linalg.norm(reference) * np.linalg.norm(actual)))
    if error > CONFIGURATION.maximum_absolute_error or cosine < CONFIGURATION.minimum_cosine_similarity:
        raise ValueError(f"Numerical parity failed: maximum_error={error}, cosine={cosine}")
    return {"maximum_absolute_error": error, "cosine_similarity": cosine}


def main() -> None:
    """Exports, checkpoints and verifies one immutable native model package."""
    repository = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=repository / ".build/owner-face-export/upstream")
    parser.add_argument("--output", type=Path, default=repository / "Type4Me/Resources/OwnerFace/OwnerFace.mlpackage")
    parser.add_argument("--report", type=Path, default=repository / ".build/owner-face-export/verification.json")
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    for field in ("cache", "output", "report"):
        setattr(args, field, getattr(args, field).resolve())
    staged = args.report.parent / "OwnerFace-float32.mlpackage"
    trace = args.report.parent / "sface-trace.pt"
    if args.output.exists() or staged.exists() or args.report.exists():
        raise FileExistsError("Refusing to overwrite a previous export; use a new --report directory")
    progress = args.report.with_name("progress.json")
    checkpoint(args.report.with_name("configuration.json"), asdict(CONFIGURATION))
    hashes = fetch_sources(args.cache, args.offline)
    checkpoint(progress, {"stage": "source_verified", "source_sha256": hashes})
    torch.set_num_threads(CONFIGURATION.torch_threads)
    model = SFaceGraph(args.cache / CONFIGURATION.model_name).cpu().eval()
    session_options = ort.SessionOptions()
    session_options.intra_op_num_threads = CONFIGURATION.torch_threads
    session_options.log_severity_level = 3
    original = ort.InferenceSession(str(args.cache / CONFIGURATION.model_name), session_options,
                                   providers=["CPUExecutionProvider"])
    rng = np.random.default_rng(CONFIGURATION.random_seed)
    cases = [
        ("random_rgb", rng.uniform(0, 255, CONFIGURATION.input_shape).astype(np.float32)),
        ("black_rgb", np.zeros(CONFIGURATION.input_shape, dtype=np.float32)),
        ("gray_rgb", np.full(CONFIGURATION.input_shape, 128, dtype=np.float32)),
        ("channel_gradient", np.broadcast_to(np.linspace(0, 255, 112, dtype=np.float32),
                                             CONFIGURATION.input_shape).copy()),
    ]
    references = []
    checks = []
    for name, data in cases:
        reference = original.run(None, {"data": data})[0]
        with torch.no_grad():
            adapted = model(torch.from_numpy(data)).numpy()
        checks.append({"name": name, "onnx_to_torch": compare(reference, adapted)})
        references.append(reference)
        checkpoint(args.report.parent / "checkpoints" / f"{name}-adapter.json", checks[-1])
    traced = torch.jit.trace(model, torch.from_numpy(cases[0][1]), strict=True)
    traced.save(str(trace))
    checkpoint(progress, {"stage": "trace_saved", "adapter_cases": checks})
    converted = ct.convert(traced, convert_to="mlprogram", minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT32, compute_units=ct.ComputeUnit.CPU_ONLY,
        inputs=[ct.TensorType(name="face_rgb", shape=CONFIGURATION.input_shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)])
    converted.short_description = "SFace MobileFaceNet face identity embedding; 112-square aligned RGB"
    converted.author = "Yaoyao Zhong et al.; OpenCV Zoo; native export by MyType"
    converted.license = "Apache-2.0; see SFace-LICENSE"
    converted.user_defined_metadata["model_version"] = CONFIGURATION.model_version
    converted.user_defined_metadata["upstream_commit"] = CONFIGURATION.zoo_commit
    converted.save(str(staged))
    checkpoint(progress, {"stage": "converted_package_saved"})
    candidate = ct.models.MLModel(str(staged), compute_units=ct.ComputeUnit.CPU_ONLY)
    for (name, data), reference, check in zip(cases, references, checks):
        check["onnx_to_coreml"] = compare(reference, candidate.predict({"face_rgb": data})["embedding"])
        checkpoint(args.report.parent / "checkpoints" / f"{name}-coreml.json", check)
    for _ in range(CONFIGURATION.warmup_iterations):
        candidate.predict({"face_rgb": cases[0][1]})
    timings = []
    for _ in range(CONFIGURATION.timing_iterations):
        started = time.perf_counter()
        candidate.predict({"face_rgb": cases[0][1]})
        timings.append((time.perf_counter() - started) * 1000)
    report = {
        "model": "SFace MobileFaceNet", "model_version": CONFIGURATION.model_version,
        "upstream_repository": "https://github.com/opencv/opencv_zoo",
        "upstream_commit": CONFIGURATION.zoo_commit, "upstream_checkpoint": CONFIGURATION.model_name,
        "license": "Apache-2.0", "source_sha256": hashes,
        "preprocessing_reference": "https://github.com/opencv/opencv/blob/"
            f"{CONFIGURATION.opencv_commit}/modules/objdetect/src/face_recognize.cpp",
        "input": {"name": "face_rgb", "shape": CONFIGURATION.input_shape,
            "dtype": "float32", "range": [0, 255], "channel_order": "RGB",
            "normalization_inside_model": "(pixel - 127.5) / 128",
            "alignment": "orientation-preserving five-landmark least-squares similarity; black border",
            "reference_landmarks": [[38.2946, 51.6963], [73.5318, 51.5014], [56.0252, 71.7366],
                                    [41.5493, 92.3655], [70.7299, 92.2041]]},
        "output": {"name": "embedding", "shape": CONFIGURATION.output_shape,
                   "normalization_in_swift": "L2 unit norm"},
        "minimum_macos": "14.0", "precision": "float32",
        "verification": {"cases": checks, "latency_ms_cpu_only": {
            "iterations": len(timings), "median": statistics.median(timings),
            "minimum": min(timings), "maximum": max(timings)},
            "real_face_accuracy_tested": False, "vision_landmark_alignment_accuracy_tested": False},
        "versions": {"torch": torch.__version__, "coremltools": ct.__version__,
                     "onnx": onnx.__version__, "onnxruntime": ort.__version__, "numpy": np.__version__},
    }
    checkpoint(args.report, report)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(staged, args.output)
    shutil.copyfile(args.cache / "LICENSE", args.output.parent / "SFace-LICENSE")
    checkpoint(args.output.parent / "source.json", report)
    checkpoint(progress, {"stage": "verified_export_complete", "output": str(args.output)})
    print(json.dumps({"output": str(args.output), "verification": report["verification"]}, indent=2))


if __name__ == "__main__":
    main()
