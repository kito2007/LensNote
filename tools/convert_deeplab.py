"""DeepLabV3 (torchvision deeplabv3_mobilenet_v3_large) → Core ML 변환 + 양자화.

앱의 기존 DeepLabV3.mlmodel(Apple 배포본, FP32 8.6MB)과 동일한 인터페이스로 맞춰
DeepLabV3Service 코드 무변경 교체가 가능하게 한다:
  입력  "image":                513×513 RGB 이미지
  출력  "semanticPredictions":  [513,513] INT32 클래스 인덱스 (VOC 21클래스 — 기존과 동일)

산출물 (tools/out/):
  DeepLabV3_fp32.mlpackage — deeplabv3_mobilenet_v3_large, FLOAT32 (변환 기준점)
  DeepLabV3_fp16.mlpackage — 〃 FLOAT16
  DeepLabV3_w8.mlpackage   — 〃 FP16 + 8bit linear symmetric weight quantization
  LRASPP_fp16.mlpackage    — lraspp_mobilenet_v3_large (모바일 특화 경량 세그), FLOAT16
  LRASPP_w8.mlpackage      — 〃 + 8bit weight quantization

사용:
  .venv/bin/python tools/convert_deeplab.py            # 전부
  .venv/bin/python tools/convert_deeplab.py lraspp     # LRASPP만
"""

import numpy as np
import torch
import torchvision
import coremltools as ct
import coremltools.optimize.coreml as cto
from pathlib import Path

SIZE = 513
OUT_DIR = Path(__file__).parent / "out"


class DeepLabWrapper(torch.nn.Module):
    """ImageNet 정규화 + argmax를 모델 안에 내장.

    - 정규화: ct.ImageType의 scale/bias는 채널 공통 scale만 지원하므로
      per-channel (x-mean)/std는 토치 그래프에 포함한다 (입력은 scale=1/255로 0~1).
    - argmax: 기존 Apple 모델처럼 logits[1,21,H,W] → 클래스 인덱스 [H,W]를 출력.
    """

    def __init__(self, model: torch.nn.Module):
        super().__init__()
        self.model = model
        self.register_buffer("mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1))

    def forward(self, x):
        x = (x - self.mean) / self.std
        out = self.model(x)["out"]                              # [1,21,513,513]
        return out.argmax(dim=1).squeeze(0).to(torch.int32)    # [513,513]


def convert(precision: ct.precision, arch: str = "deeplab") -> ct.models.MLModel:
    if arch == "lraspp":
        base = torchvision.models.segmentation.lraspp_mobilenet_v3_large(weights="DEFAULT").eval()
    else:
        base = torchvision.models.segmentation.deeplabv3_mobilenet_v3_large(weights="DEFAULT").eval()
    wrapped = DeepLabWrapper(base).eval()
    traced = torch.jit.trace(wrapped, torch.rand(1, 3, SIZE, SIZE))

    return ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=(1, 3, SIZE, SIZE),
                             scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="semanticPredictions", dtype=np.int32)],
        minimum_deployment_target=ct.target.iOS17,
        compute_precision=precision,
        convert_to="mlprogram",
    )


def quantize_w8(model: ct.models.MLModel) -> ct.models.MLModel:
    config = cto.OptimizationConfig(
        global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", dtype="int8")
    )
    return cto.linear_quantize_weights(model, config=config)


def main():
    import sys
    OUT_DIR.mkdir(exist_ok=True)
    only = sys.argv[1] if len(sys.argv) > 1 else None

    if only in (None, "deeplab"):
        print("== DeepLabV3 FP32 변환 ==")
        convert(ct.precision.FLOAT32).save(str(OUT_DIR / "DeepLabV3_fp32.mlpackage"))

        print("== DeepLabV3 FP16 변환 ==")
        fp16 = convert(ct.precision.FLOAT16)
        fp16.save(str(OUT_DIR / "DeepLabV3_fp16.mlpackage"))

        print("== DeepLabV3 W8 양자화 ==")
        quantize_w8(fp16).save(str(OUT_DIR / "DeepLabV3_w8.mlpackage"))

    if only in (None, "lraspp"):
        print("== LRASPP FP16 변환 ==")
        lraspp_fp16 = convert(ct.precision.FLOAT16, arch="lraspp")
        lraspp_fp16.save(str(OUT_DIR / "LRASPP_fp16.mlpackage"))

        print("== LRASPP W8 양자화 ==")
        quantize_w8(lraspp_fp16).save(str(OUT_DIR / "LRASPP_w8.mlpackage"))

    for p in sorted(OUT_DIR.glob("*.mlpackage")):
        size = sum(f.stat().st_size for f in p.rglob("*") if f.is_file())
        print(f"{p.name}: {size / 1024 / 1024:.1f} MB")


if __name__ == "__main__":
    main()
