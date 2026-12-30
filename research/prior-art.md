# Prior art

What may be reused as code, and what only as an idea. Checked on GitHub on 2026-12-31. This is an engineering reading of the license files, not legal advice.

## Commits

| Project | Commit | Repository license (file) |
|---|---|---|
| exelban/stats | `54a5e2c10af6f51d7cb06f5dd33af5f740d8d03e` | MIT (`LICENSE`) |
| tw93/Mole | `57b91b9f48d43e3fe809ffe8efc0b5dbc5e5cc40` | GPL-3.0 (`LICENSE`) |
| alienator88/Pearcleaner | `7724df7111bff82ae243301cf701992ef05ecf19` | Apache-2.0 with Commons Clause (`LICENSE.md`) |
| qarmin/czkawka | `08fe47e9b16aaad5f4c77125a4b926f10688830c` | MIT for code, CC BY 4.0 for images and audio (`README.md`) |
| freedomtan/sensors | `595f675ad3697debbdf966e98ed8ab23ad2bfb6c` | BSD-3-Clause (`LICENSE`) |
| yujitach/MenuMeters | `289351048c0dac005aa8f044614094525f10e79d` | GPL-2.0 (`LICENSE`) |

## Files

Commits as above. "No other origin" means the file header names only the project author and no other license.

| Project | File | License | Verdict | Useful for |
|---|---|---|---|---|
| stats | `Modules/Sensors/bridge.h` | MIT, header says "Based on" a MenuMeters file (GPL-2.0 repository) | ideas only | sensors (HID declarations) |
| stats | `Modules/Sensors/reader.m` | MIT, no other origin in its own header, but uses `bridge.h` and follows the same lineage | ideas only | sensors (`IOHIDEventSystemClient` temperature reading) |
| stats | `Modules/Sensors/readers.swift` | MIT, no other origin | code with notice (not the calls into the two files above) | sensors (grouping, keys) |
| stats | `SMC/smc.swift` | MIT, no other origin | code with notice | sensors (SMC keys, not HID) |
| stats | `Modules/Battery/readers.swift` | MIT, no other origin | code with notice | battery (`AppleSmartBattery`, power sources), top processes by power |
| stats | `Modules/CPU/readers.swift`, class `ProcessReader` | MIT, no other origin for this class. Another part of the file is "inspired by" shank03/StatsBar (MIT) | code with notice, this class only | process lists (CPU) |
| stats | `Modules/RAM/readers.swift`, class `ProcessReader` | MIT, no other origin | code with notice | process lists (memory, grouped) |
| stats | `Kit/helpers.swift`, `TopProcess` and `processList` | MIT, no other origin | code with notice | process lists (shared helpers) |
| freedomtan/sensors | `sensors/sensors.m` | BSD-3-Clause (no file header) | code with notice | sensors (HID temperature on Apple hardware) |
| MenuMeters | `hardware_reader/applesilicon_hardware_reader.m` | GPL-2.0 repository | ideas only | sensors |
| Mole | all files | GPL-3.0 | ideas only | app cleanup, battery, process lists |
| Pearcleaner | all files | Apache-2.0 with Commons Clause | ideas only | app cleanup |
| czkawka | `czkawka_core/src/tools/duplicate/core.rs` | MIT (`czkawka_core/LICENSE_MIT`, `czkawka_core/Cargo.toml`) | code with notice | duplicates |
| czkawka | `czkawka_core/src/tools/similar_images/core.rs` | MIT, same files | code with notice | similar images |
| czkawka | `czkawka_core/src/common/bk_tree/mod.rs` | MIT, header says "Based on bk-tree 0.5.0 by Eugene Bulkin (MIT)" | code with both notices | similar images (lookup by distance) |

## Notes

- HID temperature: the MenuMeters file credits fermion-star/apple_sensors (`temp_sensor.m`, no license found), which credits freedomtan/sensors. Stats is MIT, but because of this chain take the code from freedomtan/sensors (BSD-3-Clause) or write it from the IOKit interface.
- Pearcleaner: the Commons Clause removes the right to sell the software or a service whose value comes mainly from it. That condition cannot be passed on inside an Apache-2.0 app, so no code.
- czkawka: the MIT files above are Rust. A Swift translation still counts as reuse and needs the notice. Dependencies such as `image_hasher` were not checked. Icons are CC BY 4.0 and are not covered here.

## Rule for contributors

A file that reuses code names its source in a header comment (project, file path, commit SHA, license) and adds that project's notice to `NOTICE` in the same change. This applies to copied, adapted and translated code. Projects marked "ideas only" may inform behavior and layout, but none of their code, text or artwork is copied.

## Notices to paste into NOTICE

Nothing has been reused yet, so `NOTICE` holds none of these. Paste only the ones that apply.

exelban/stats:

```
This product includes code from Stats (https://github.com/exelban/stats),
used under the MIT License.

MIT License

Copyright (c) 2019 Serhiy Mytrovtsiy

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

freedomtan/sensors:

```
This product includes code from sensors (https://github.com/freedomtan/sensors),
used under the BSD 3-Clause License.

BSD 3-Clause License

Copyright (c) 2016-2018, "freedom" Koan-Sin Tan
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

* Redistributions of source code must retain the above copyright notice, this
  list of conditions and the following disclaimer.

* Redistributions in binary form must reproduce the above copyright notice,
  this list of conditions and the following disclaimer in the documentation
  and/or other materials provided with the distribution.

* Neither the name of the copyright holder nor the names of its
  contributors may be used to endorse or promote products derived from
  this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

```

qarmin/czkawka (core):

```
This product includes code from Czkawka (https://github.com/qarmin/czkawka),
used under the MIT License.

MIT License

Copyright (c) 2020-2026 Rafał Mikrut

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

If `bk_tree/mod.rs` is reused, also carry over the copyright and MIT text of bk-tree (https://github.com/eugene-bulkin/rust-bk-tree), taken from that repository at the time of reuse.
