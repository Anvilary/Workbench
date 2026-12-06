# Chromium en-US Spellcheck Test Fixture

This directory contains the pinned `en-US-10-2.bdic` Hunspell dictionary fixture used by `packages/desktop/tests/e2e/browser/browser-devtools-and-spellcheck.test.mjs` so Electron spellcheck tests run deterministically offline without contacting `chromium.googlesource.com` during CI or local validation.

## Upstream Provenance

- **Repository**: `https://chromium.googlesource.com/chromium/deps/hunspell_dictionaries.git`
- **Pinned Revision**: `cee14e319bb7603a1157bb4d1e216be64ee82b77`
- **Upstream `en-US` Origin**: SCOWL (2020.12.07) plus Chromium `en_US.dic_delta` additions, compiled via Chromium `convert_dict`.

## Licensing

- `README_en_US.txt`: SCOWL copyright and permissive MIT/BSD/Public Domain notices for the `en_US` word list and affix file.
- `README.chromium`, `COPYING`, `LICENSE`: Chromium `hunspell_dictionaries` notices (`MPL 1.1 / GPL 2.0 / GPL 3.0 / LGPL 2.1 / LGPL 3.0` and Apache-2.0/BSD terms included in `LICENSE`).

## Integrity Verification (SHA-256)

- `en-US-10-2.bdic`: `b0d80e6b6c5491879365e176ecbd98074602a663429bcfcfb0a5a8375c051f13`
- `en_US.dic`: `f0b1a234bd178bdd01875b2a392a9647f888b8fe879f79c52aae62c2759b3647`
- `en_US.aff`: `c7a8c4d08c29d237880844b1623099f59092602f189be38ce3912e457ff38bc1`
- `en_US.dic_delta`: `3c7f0ecc1689998583fb0905f59b1acf231ae8c2e31951b1a5dc3bc2341ea1c6`
