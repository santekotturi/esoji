"""Remove a Person's face-identity model for the iPhone: FaceNet (Inception-ResNet-v1) trained on VGGFace2, from
facenet-pytorch, converted to Core ML. The result is iPhone/Esoji/FaceModel/FaceNet.mlpackage (bundled in the app;
licences in iPhone/Esoji/FaceModel/LICENSE.md).

Run scripts/bootstrap-face.sh for the app. For experiments, pass a separate --out path.

Downloads two pinned files (checked by SHA-256) from facenet-pytorch's GitHub: the model's source and its released
VGGFace2 weights. The input is a 160 x 160 RGB face crop (0..255); facenet-pytorch's fixed_image_standardization,
(x - 127.5) / 128, is built into the model. The output is the 512-number embedding, unit length.
"""
import argparse
import hashlib
import os
import sys
import tempfile
import urllib.request

SOURCE = ("https://raw.githubusercontent.com/timesler/facenet-pytorch/787da06156087cd6b616fe6608213722bddc30cd/models/inception_resnet_v1.py",
          "ed9ad5168bb45da68850a4e84667eb665226068a95ec9fdd03fb554850d7b749")
WEIGHTS = ("https://github.com/timesler/facenet-pytorch/releases/download/v2.2.9/20180402-114759-vggface2.pt",
           "281cebca8662831adb987a874bdcb36e73f5b1c6dc5ee5878f305e985625d99b")


def verify(path, sha):
    with open(path, "rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    if digest != sha:
        sys.exit(f"{path}: sha256 {digest}, expected {sha}")


def fetch(url, sha, work):
    path = os.path.join(work, os.path.basename(url))
    if not os.path.exists(path):
        with tempfile.TemporaryDirectory(dir=work) as tmp:
            download = os.path.join(tmp, "download")
            urllib.request.urlretrieve(url, download)
            verify(download, sha)
            os.replace(download, path)
    else:
        verify(path, sha)
    return path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("work")
    ap.add_argument("--bits", type=int, default=6, choices=[4, 6, 8, 16])
    ap.add_argument("--out")
    a = ap.parse_args()
    os.makedirs(a.work, exist_ok=True)

    import coremltools as ct
    import coremltools.optimize.coreml as cto
    import torch
    import numpy as np

    np.random.seed(0)
    torch.manual_seed(0)

    src = open(fetch(*SOURCE, a.work)).read()
    # Its imports for downloading weights are dropped: this script loads the pinned file itself.
    for line in ("import requests\n", "from requests.adapters import HTTPAdapter\n",
                 "from .utils.download import download_url_to_file\n"):
        src = src.replace(line, "")
    ns = {"__name__": "inception_resnet_v1"}
    exec(compile(src, "inception_resnet_v1.py", "exec"), ns)
    model = ns["InceptionResnetV1"](classify=False)
    state = torch.load(fetch(*WEIGHTS, a.work), map_location="cpu", weights_only=True)
    # the 8,631-person classifier is for training only
    state = {k: v for k, v in state.items() if not k.startswith("logits.")}
    missing, unexpected = model.load_state_dict(state, strict=False)
    if missing or unexpected:
        sys.exit(f"weights don't fit: missing {missing}, unexpected {unexpected}")
    model.eval()

    traced = torch.jit.trace(model, torch.rand(1, 3, 160, 160))
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="face", shape=(1, 3, 160, 160), color_layout=ct.colorlayout.RGB,
                             scale=1 / 128.0, bias=[-127.5 / 128.0] * 3)],
        outputs=[ct.TensorType(name="embedding")],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.iOS18,
    )
    if a.bits == 8:
        ml = cto.linear_quantize_weights(ml, cto.OptimizationConfig(
            global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048)))
    elif a.bits in (4, 6):
        ml = cto.palettize_weights(ml, cto.OptimizationConfig(
            global_config=cto.OpPalettizerConfig(mode="kmeans", nbits=a.bits, granularity="per_grouped_channel",
                                                 group_size=16, weight_threshold=2048)))
    ml.short_description = ("FaceNet (Inception-ResNet-v1, VGGFace2) face embedding, from facenet-pytorch (MIT). "
                            "Input: a 160x160 RGB face crop. Output: 512 numbers, unit length.")
    ml.license = "MIT (facenet-pytorch, davidsandberg/facenet); trained on VGGFace2 (CC BY-SA 4.0)"
    out = a.out or os.path.join(a.work, f"FaceNet-{a.bits}.mlpackage")
    ml.save(out)
    print(out)


if __name__ == "__main__":
    main()
