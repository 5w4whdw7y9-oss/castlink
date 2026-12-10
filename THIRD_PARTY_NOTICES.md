# Third-Party Notices

CastLink is distributed under the GNU Affero General Public License v3.0 (see [`LICENSE`](LICENSE)). Its architecture, casting core,
simulation and user interface are written for this project; a small number of source files contain code adapted from other
open-source projects, listed in [Source files adapted from other open-source projects](#source-files-adapted-from-other-open-source-projects) below.
The repository does not vendor third-party source trees; the external Swift packages locked in [`Package.resolved`](Package.resolved) are fetched by Swift Package Manager at build time.

> This file is checked against `Package.resolved` by `Tools/ci/check-third-party-notices.py` (run in `Tools/ci/gate.sh`). Whenever a dependency is added, removed, or upgraded in `Package.resolved`, update the pinned table and notices below.

## Pinned Dependencies

| Identity | Version | License | Repository |
|---|---|---|---|
| `swift-asn1` | `1.7.5` | Apache-2.0 | `https://github.com/apple/swift-asn1.git` |
| `swift-crypto` | `3.15.1` | Apache-2.0 (delegates to Apple CryptoKit on Apple platforms; bundles BoringSSL on Linux) | `https://github.com/apple/swift-crypto.git` |

---

## `swift-crypto` (3.15.1) — Apache License 2.0

Repository: <https://github.com/apple/swift-crypto.git>

Verbatim `NOTICE.txt` from `swift-crypto` 3.15.1:

```text
                            The SwiftCrypto Project
                            =======================

Please visit the SwiftCrypto web site for more information:

  * https://github.com/apple/swift-crypto

Copyright 2019 The SwiftCrypto Project

The SwiftCrypto Project licenses this file to you under the Apache License,
version 2.0 (the "License"); you may not use this file except in compliance
with the License. You may obtain a copy of the License at:

  https://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
License for the specific language governing permissions and limitations
under the License.

Also, please refer to each LICENSE.<component>.txt file, which is located in
the 'license' directory of the distribution file, for the license terms of the
components that this product depends on.

-------------------------------------------------------------------------------

This product contains test vectors from Google's wycheproof project.

  * LICENSE (Apache License 2.0):
    * https://github.com/C2SP/wycheproof/blob/31387e2cd596587c859c611027b6a44d2e2b65ff/LICENSE
  * HOMEPAGE:
    * https://github.com/google/wycheproof

---

This product contains a derivation of various files from SwiftNIO.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-nio
```

Note on platform backends: on Apple platforms (iOS / macOS), `swift-crypto` forwards cryptographic operations to Apple's system `CryptoKit` framework; on Linux (CI / simulation), `swift-crypto` compiles its bundled `CCryptoBoringSSL` target (derived from Google BoringSSL / OpenSSL, subject to the BoringSSL ISC/OpenSSL/MIT-derived license terms included in the upstream `swift-crypto` package).

---

## `swift-asn1` (1.7.5) — Apache License 2.0

Repository: <https://github.com/apple/swift-asn1.git>

Verbatim `NOTICE.txt` from `swift-asn1` 1.7.5:

```text
                            The SwiftASN1 Project
                            =====================

Please visit the SwiftASN1 web site for more information:

  * https://github.com/apple/swift-asn1

Copyright 2022 The SwiftASN1 Project

The SwiftASN1 Project licenses this file to you under the Apache License,
version 2.0 (the "License"); you may not use this file except in compliance
with the License. You may obtain a copy of the License at:

  https://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS, WITHOUT
WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
License for the specific language governing permissions and limitations
under the License.

Also, please refer to each LICENSE.txt file, which is located in
the 'license' directory of the distribution file, for the license terms of the
components that this product depends on.

---

This product contains derivations of various scripts from SwiftNIO.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-nio

---

This product contains derivations of various scripts from Swift OpenAPI Generator.

  * LICENSE (Apache License 2.0):
    * https://www.apache.org/licenses/LICENSE-2.0
  * HOMEPAGE:
    * https://github.com/apple/swift-openapi-generator
```

---

## Source files adapted from other open-source projects

改写自其他开源项目的源文件。The files below contain passages adapted from the upstream files named next to them. Each of our
files states this at its top, except where its entry says otherwise. The "upstream file header" lines are copied verbatim
from the top of the upstream file (copyright line, license identifier, and the upstream's own statement of origin); where the
upstream file has no header, the statement from the upstream repository is quoted instead.

### From CarWithin — <https://github.com/xmz28/CarWithin> (compared at commit `cffbf58`)

- `Sources/Protocols/CarLifeProtocol/CarLifeSession.swift`, `CarLifeProto.swift`, `CarLifeFraming.swift`
  ← `App/CarLifeOutput.swift`. Upstream file header:

  ```text
  // SPDX-FileCopyrightText: 2026 OpenXPlay.org
  // SPDX-License-Identifier: AGPL-3.0-only
  // Swift port of OpenXPlay-Stream kotlin/carlife (CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput,
  // CarlifeSession, CarlifeOutput, ReceiverProfile). Experimental; see THIRD_PARTY_NOTICES.txt.
  ```

- `Sources/Protocols/CarPlayScreenStream/AudioStream.swift` ← `Sources/TDSCarKitCore/AudioStream.swift`. Upstream file header:

  ```text
  // SPDX-License-Identifier: GPL-3.0-or-later
  // AirPlay RTP audio layout adapted from PlayPort AudioStream.kt.
  ```

- `Sources/Protocols/CarPlayScreenStream/ScreenStream.swift` ← `Sources/TDSCarKitCore/ScreenStream.swift`. Upstream file header:

  ```text
  // SPDX-License-Identifier: GPL-3.0-or-later
  // AirPlay screen framing adapted from PlayPort ScreenStream.kt.
  ```

- `Sources/Protocols/CarPlayReceiverControl/CarPlayReceiverInfo.swift` (the four HID descriptors, the touch report bytes and the
  audio format table) ← `App/CarPlayInfo.swift`. Upstream file header:

  ```text
  // SPDX-License-Identifier: GPL-3.0-or-later
  // Capability profile adapted from PlayPort AirPlayInfoPlist/AirPlayHid.
  ```

- `Sources/Experimental/CoreAccessoriesBridge/CoreAccessoriesBridge.m` (the runtime lookup of the transport client class and the
  start / stop skeleton) ← `App/DirectAccessoryTransport.m`. The upstream file has no header; the `LICENSE` at the root of the
  CarWithin repository is the GNU Affero General Public License, version 3.

- `Sources/Experimental/CarPlaySameDevice/CarPlayAuthSetupResponder.swift` (the check of the `auth-setup` request, the derivation
  of the two keys and the digest, and the layout of the response) ← `Sources/TDSCarKitCore/MFiSAP.swift`. Recorded here only;
  our file carries no statement at its top. Upstream file header:

  ```text
  // SPDX-License-Identifier: GPL-3.0-or-later
  // Native Swift adaptation of the MFiSAP message construction described by
  // PlayPort / DiPlay / xcertplay's MfiSapAuthSetup.kt. See THIRD_PARTY_NOTICES.txt.
  ```

CarWithin's own `THIRD_PARTY_NOTICES.txt` says about these upstream files (quoted in part):

```text
MFiSAP.swift and Pairing.swift adapt the accessory authentication message layout and cryptographic
construction from PlayPort's MfiSapAuthSetup.kt, PairVerify.kt and ControlCipher.kt, originating in DiPlay/xcertplay:
https://github.com/youcci/playport
https://github.com/shihabal3amri/DiPlay
https://github.com/shilapi/xcertplay
Those projects are licensed GPL-3.0. LICENSE is preserved here; this native
implementation is distributed under GPL-3.0-or-later.

ScreenStream.swift, CarPlayMediaSession.swift, CarPlayInfo.swift and MediaTiming
adapt PlayPort screen, event, clock, capability and HID layouts under GPL-3.0-or-later.

AudioStream.swift and CarPlayAudio.swift adapt PlayPort AudioStream/PCM wire
formats under GPL-3.0-or-later; playback uses native AVFoundation.

App/CarLifeOutput.swift is a Swift port of OpenXPlay-Stream kotlin/carlife
(CarlifeFraming, Proto, CarlifeCrypto, CarlifeInput, CarlifeSession, CarlifeOutput, ReceiverProfile),
Copyright 2026 OpenXPlay.org, licensed AGPL-3.0-only:
https://github.com/OpenXPlay/OpenXPlay-Stream
```

The same file describes PlayPort's code as "originating in DiPlay/xcertplay", lists <https://github.com/youcci/playport>,
<https://github.com/shihabal3amri/DiPlay> and <https://github.com/shilapi/xcertplay>, and says "Those projects are licensed GPL-3.0."
These further-upstream projects have not been compared with our files directly; the statements above are CarWithin's.

### From DashCast.Ford — <https://github.com/ccb6d/DashCast.Ford> (compared at commit `4d4a4e2`)

- `Sources/Protocols/EasyConnProtocol/EasyConnTouch.swift` (decoding of the `0x40010` touch packet and the mapping of car-screen
  coordinates back to the source) ← `App/EasyConnWire.swift`. The upstream file has no header; the `NOTICE` at the root of the
  DashCast.Ford repository says (quoted in part):

  ```text
  This repository is a modified derivative of shaoqilan/DashCast.Haojue:
  https://github.com/shaoqilan/DashCast.Haojue (base commit 76f193d, version 1.0.0, build 50),
  which itself is an independently maintained derivative of thomasdye12/tds-car-kit:
  https://github.com/thomasdye12/tds-car-kit
  ...
  This combined project continues to be distributed under GPL-3.0-or-later.
  The complete GNU GPL version 3 text is preserved verbatim in LICENSE.
  Original copyright, SPDX and source-attribution notices remain in their files.
  Copyright in upstream work remains with the respective upstream authors.
  ```

### From pyatv — <https://github.com/postlund/pyatv> (compared at version 0.18.0)

- `Sources/Protocols/OPACK/OPACK.swift` (the encoder) ← `pyatv/support/opack.py`. The upstream file has no header; the
  `LICENSE.md` of pyatv, in full:

  ```text
  # The MIT License (MIT)

  Copyright (c) 2020 Pierre Ståhl

  Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

  The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
  ```

The full text of the GNU Affero General Public License version 3 is in [`LICENSE`](LICENSE). The GNU General Public License
version 3 referred to by the upstream headers above is published at <https://www.gnu.org/licenses/gpl-3.0.txt>.
