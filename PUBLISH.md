# Listing GradesKit

## Swift Package Index (browser step, about one minute)

The index's own rules (PackageList `AGENTS.md` and the issue template) say an automated tool must not
open this issue through the API or `gh`, because GitHub drops the `Add Package` label and the bot never
picks it up. A person opens the prefilled form while signed in to GitHub:

https://github.com/SwiftPackageIndex/PackageList/issues/new?template=add_package.yml&title=Add+GradesKit&list=https%3A%2F%2Fgithub.com%2Fsmart-sites%2Fgrades-swift.git

- Title: `Add GradesKit`
- New Packages: `https://github.com/smart-sites/grades-swift.git`

Press "Create". The bot validates the package and opens the pull request itself.

Requirements already met: public GitHub repo, `Package.swift` in the root, Swift 5.9 tools, semantic
version tag `0.1.0`, `swift package dump-package` and `swift build` pass in CI (macOS and Linux).

## New versions

Tag a semantic version (`git tag -a 0.2.0 -m 0.2.0 && git push origin 0.2.0`); the index picks it up.
