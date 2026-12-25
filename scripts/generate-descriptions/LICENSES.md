# Description Sources and Attribution

The `descriptions.json` corpus bundled with Installory contains short
one-line package summaries sourced from the following public APIs:

## Homebrew

**Source:** formulae.brew.sh (the official Homebrew formula/cask API)
**Field used:** `desc` (formula) / `desc` (cask)
**License:** BSD 2-Clause License; see `LICENSE.txt` in Homebrew/homebrew-core
  and `LICENSE` in Homebrew/homebrew-cask, both copied into
  `App/Resources/ThirdPartyNotices.txt`.

## PyPI

**Source:** pypi.org/pypi/{name}/json (the official PyPI JSON API)
**Field used:** `info.summary`
**License:** Package metadata on PyPI is user-submitted. Descriptions are
  typically under each package's own license. The PyPI service itself is
  provided by the Python Software Foundation.

## npm

**Source:** registry.npmjs.org/{name}/latest (the official npm registry API)
**Field used:** `description`
**License:** Package metadata on npm is user-submitted. Descriptions are
  typically under each package's own license. The npm registry is operated
  by npm, Inc.

---

Installory uses only the short summary/description field from each registry.
When a package has no description, npm fills that field with the first lines of
its README; the generator removes the markup and drops entries that don't
describe the package. The remaining text is the package author's own, shortened
to 200 characters. A few entries for popular npm tools are written by hand (see
`CURATED_DESCRIPTIONS` in `generate.py`). This use is consistent with the public
nature of package registries, whose purpose is precisely to make package
metadata discoverable.
