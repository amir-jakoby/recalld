# Third-Party Licenses & Notices

`recalld` is licensed under the Apache License, Version 2.0 (see `LICENSE`).
This file preserves the copyright notices, license terms, and upstream notices for third-party open-source packages linked into `Recalld.app` and/or `Contents/Helpers/recalld`.

## Direct & Transitive Linked Dependencies

| Package | License | Upstream |
| :--- | :--- | :--- |
| GRDB.swift | MIT | https://github.com/groue/GRDB.swift |
| modelcontextprotocol/swift-sdk (`1.0.0`) | Apache-2.0 & MIT (transitioning; see below) | https://github.com/modelcontextprotocol/swift-sdk |
| argmaxinc/argmax-oss-swift (`1.2.0`, WhisperKit & SpeakerKit) | MIT (with Apache-2.0 `swift-transformers` notice below) | https://github.com/argmaxinc/argmax-oss-swift |
| huggingface/swift-transformers (incorporated in ArgmaxCore) | Apache-2.0 | https://github.com/huggingface/swift-transformers |
| Microsoft ONNX Runtime (`1.32.0`) | MIT | https://github.com/microsoft/onnxruntime |
| apple/swift-log | Apache-2.0 | https://github.com/apple/swift-log |
| apple/swift-crypto | Apache-2.0 | https://github.com/apple/swift-crypto |
| apple/swift-system | Apache-2.0 | https://github.com/apple/swift-system |
| jpsim/Yams | MIT | https://github.com/jpsim/Yams |

---

## Preserved Copyright & Permission Notices (MIT-Licensed Components)

- **GRDB.swift:** `Copyright (C) 2015-2025 Gwendal Roué`
- **Argmax OSS Swift (WhisperKit & SpeakerKit):** `Copyright (c) 2024 argmax, inc.`
- **Model Context Protocol Swift SDK (MIT-licensed contributions):** `Copyright (c) 2024-2025 Model Context Protocol a Series of LF Projects, LLC.`
- **Microsoft ONNX Runtime:** `Copyright (c) Microsoft Corporation`
- **Yams:** `Copyright (c) 2016 JP Simard.`

Each of the MIT-licensed components listed above is distributed under the MIT License:

```text
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## Apache-2.0 Components & Upstream Notices

The following components are licensed under the **Apache License, Version 2.0** (full canonical text included in `LICENSE`):

- **swift-transformers (incorporated into Argmax OSS under `Sources/ArgmaxCore/External`):**
  `Copyright 2022 Hugging Face SAS.`
  Derived files modified by Argmax, Inc. retain their original copyright notices and are distributed under the Apache License, Version 2.0 (`https://github.com/huggingface/swift-transformers`).
- **Model Context Protocol Swift SDK (Apache-2.0 licensed contributions):**
  `https://github.com/modelcontextprotocol/swift-sdk` (undergoing transition from MIT to Apache-2.0; contributions relicensed or contributed under Apache-2.0 are distributed under Apache-2.0, while prior MIT contributions remain under MIT above).
- **apple/swift-log**, **apple/swift-crypto**, and **apple/swift-system** (`Copyright (c) Apple Inc. and the Swift project authors`, Apache License, Version 2.0).

---

## Optional Separately Downloaded Local Model Packs (`scripts/fetch-models.sh`)

These model weights are **not** bundled in source or binary distributions and are downloaded only on explicit user action:
- **Rivok/paddleocr-hebrew** — Apache-2.0 (`https://huggingface.co/Rivok/paddleocr-hebrew`)
- **ivrit-ai/whisper-large-v3-turbo CoreML** — see upstream model card (`https://huggingface.co/eranshir/ivrit-ai-whisper-large-v3-turbo-coreml`)
- **argmaxinc/whisperkit-coreml & openai/whisper-large-v3 tokenizer** — MIT (`https://huggingface.co/argmaxinc/whisperkit-coreml`, `https://huggingface.co/openai/whisper-large-v3`)
- **argmaxinc/speakerkit-coreml** — Creative Commons Attribution 4.0 International (`CC-BY-4.0`, `https://huggingface.co/argmaxinc/speakerkit-coreml`)
- **hotchpotch/bekko-embedding-v1-a8m & hotchpotch/bekko-embedding-v1-a25m** (opt-in neural embedding packs) — MIT (`https://huggingface.co/hotchpotch/bekko-embedding-v1-a25m`, `Copyright (c) hotchpotch`)
