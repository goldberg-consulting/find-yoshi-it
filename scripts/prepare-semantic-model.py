#!/usr/bin/env python3
"""Build the pinned, local BGE model on macOS (Python 3.11). No user files read."""
import argparse
import json
import os
import pathlib
import subprocess
import types

os.environ['HF_HUB_DISABLE_TELEMETRY'] = '1'
os.environ['DO_NOT_TRACK'] = '1'
os.environ['TOKENIZERS_PARALLELISM'] = 'false'
import coremltools as ct
import numpy as np
import torch
from transformers import AutoModel, AutoTokenizer

NAME = 'BAAI/bge-small-en-v1.5'
REVISION = '5c38ec7c405ec4b44b94cc5a9bb96e735b38267a'
PREFIX = 'Represent this sentence for searching relevant passages: '
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--output', type=pathlib.Path, default=pathlib.Path('build/semantic-model'))
args = parser.parse_args()
out = args.output.resolve()
out.mkdir(parents=True, exist_ok=True)
tokenizer = AutoTokenizer.from_pretrained(NAME, revision=REVISION)
model = AutoModel.from_pretrained(NAME, revision=REVISION, attn_implementation='eager').eval()

# BERT's float32 minimum overflows to -inf in FP16, yielding 0 * infinity.
# A finite negative mask retains softmax suppression; validate against PyTorch below.
def extended_mask(self, attention_mask, input_shape, device=None, dtype=None):
    return (1.0 - attention_mask[:, None, None, :].to(dtype=torch.float32)) * -10000.0
model.get_extended_attention_mask = types.MethodType(extended_mask, model)

class Encoder(torch.nn.Module):
    def __init__(self):
        super().__init__()
        self.model = model
    def forward(self, input_ids, attention_mask):
        hidden = self.model(input_ids=input_ids, attention_mask=attention_mask, return_dict=False)[0][:, 0, :]
        return torch.nn.functional.normalize(hidden, p=2, dim=1)

encoder = Encoder().eval()
example = (torch.ones((1, 32), dtype=torch.int32), torch.ones((1, 32), dtype=torch.int32))
traced = torch.jit.trace(encoder, example)
converted = ct.convert(traced, inputs=[
    ct.TensorType(name=name, shape=(ct.RangeDim(1, 32, default=1), ct.RangeDim(16, 512, default=32)), dtype=np.int32)
    for name in ['input_ids', 'attention_mask']
], outputs=[ct.TensorType(name='embedding')], minimum_deployment_target=ct.target.macOS14,
   compute_precision=ct.precision.FLOAT16)
# Fail the build if conversion corrupts the model. Exercise masked, long, and batched inputs.
samples = [PREFIX + 'When did I work at Acme?', 'Acme | Engineer | 2019–2022', 'Long document. ' * 250]
for text in samples:
    inputs = tokenizer(text, return_tensors='np', truncation=True, max_length=512, padding='max_length')
    inputs = {key: inputs[key].astype(np.int32) for key in ['input_ids', 'attention_mask']}
    actual = converted.predict(inputs)['embedding'][0]
    with torch.no_grad():
        expected = encoder(*(torch.from_numpy(inputs[key]) for key in inputs)).numpy()[0]
    cosine = np.dot(actual, expected) / (np.linalg.norm(actual) * np.linalg.norm(expected))
    if not np.isfinite(actual).all() or cosine < .999:
        raise RuntimeError(f'Core ML conversion failed parity check: {cosine}')

batch_inputs = tokenizer(samples, return_tensors='np', truncation=True, max_length=128, padding='max_length')
batch_inputs = {key: batch_inputs[key].astype(np.int32) for key in ['input_ids', 'attention_mask']}
actual_batch = converted.predict(batch_inputs)['embedding']
with torch.no_grad():
    expected_batch = encoder(*(torch.from_numpy(batch_inputs[key]) for key in batch_inputs)).numpy()
for row in range(len(samples)):
    cosine = np.dot(actual_batch[row], expected_batch[row]) / (
        np.linalg.norm(actual_batch[row]) * np.linalg.norm(expected_batch[row])
    )
    if not np.isfinite(actual_batch[row]).all() or cosine < .999:
        raise RuntimeError(f'Core ML batched conversion failed parity check on row {row}: {cosine}')
package = out / 'BGE.mlpackage'
converted.save(str(package))
subprocess.run(['xcrun', 'coremlcompiler', 'compile', str(package), str(out)], check=True)
tokenizer.save_vocabulary(str(out))
(out / 'manifest.json').write_text(json.dumps({
    'model': NAME, 'revision': REVISION, 'dimension': 384, 'queryPrefix': PREFIX, 'format': 1
}, indent=2))
license_path = pathlib.Path(__file__).resolve().parent / 'BGE-LICENSE.txt'
(out / 'LICENSE.txt').write_bytes(license_path.read_bytes())
print(f'Validated local model ready: {out}')
