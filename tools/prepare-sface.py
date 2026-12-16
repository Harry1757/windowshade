# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = [
#     "coremltools==9.0",
#     "numpy==1.26.4",
#     "onnx==1.17.0",
#     "onnx2torch==1.5.15",
#     "torch==2.7.0",
#     "torchvision==0.22.0",
# ]
# ///

from hashlib import sha256
from pathlib import Path
import sys
from urllib.request import urlopen

import coremltools as ct
import onnx
from onnx2torch import convert
import torch


revision = "ba91a3b91d00d76e86540d4013f944bd6b514e39"
model_path = f"opencv/opencv_zoo/{revision}/models/face_recognition_sface"
expected_hash = "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"


def main(destination: Path) -> None:
    with urlopen(f"https://media.githubusercontent.com/media/{model_path}/face_recognition_sface_2021dec.onnx", timeout=60) as response:
        model_bytes = response.read()
    if sha256(model_bytes).hexdigest() != expected_hash:
        raise ValueError("SFace 모델 체크섬이 일치하지 않습니다")
    network = convert(onnx.load_model_from_string(model_bytes)).eval()
    with torch.no_grad():
        image = torch.zeros(1, 3, 112, 112)
        traced = torch.jit.trace(network, image)
        model = ct.convert(
            traced,
            inputs=[ct.ImageType(name="face", shape=image.shape, color_layout=ct.colorlayout.RGB)],
            outputs=[ct.TensorType(name="embedding")],
            minimum_deployment_target=ct.target.macOS14,
            compute_precision=ct.precision.FLOAT32,
        )
    model.save(destination / "SFace.mlpackage")
    with urlopen(f"https://raw.githubusercontent.com/{model_path}/LICENSE", timeout=30) as response:
        (destination / "SFace-LICENSE.txt").write_bytes(response.read())


if __name__ == "__main__":
    main(Path(sys.argv[1]))
