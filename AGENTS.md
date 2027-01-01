# aurko

Arch packages, one folder each, installed with paru.

## Package names

Follow the [Arch package naming rules](https://wiki.archlinux.org/title/Arch_package_guidelines#Package_naming):

- Lowercase letters, digits and `@ . _ + -` only, and never starting with a hyphen or a dot.
- `-bin` for packages that ship a prebuilt program, `-git` and the like for packages built from a repository.
- A suffixed package has the plain name in `provides` and `conflicts`.
- Commands, menu entries and install folders keep the plain name, without the suffix.

## Packaging

Follow the [Arch package guidelines](https://wiki.archlinux.org/title/Arch_package_guidelines) and the [AUR submission guidelines](https://wiki.archlinux.org/title/AUR_submission_guidelines). Let makepkg and pacman do the work instead of custom scripts:

- List every download in `source`, pinned to a version and with a real checksum. Never download anything in a build function.
- Unpack and patch in `prepare()`, test in `check()`, and only install files in `package()`.
- `check()` must not start the packaged program.
- List every direct dependency, including the tools that launchers and `.install` scripts call. Use `makedepends`, `checkdepends` and `optdepends` for the rest.
- Put licenses in `/usr/share/licenses/$pkgname`.
- Use a `.install` script for work that pacman cannot do by itself, such as cleaning up on removal.
- Raise `pkgrel` when the package changes but `pkgver` does not.
- Generate `.SRCINFO` with `makepkg --printsrcinfo > .SRCINFO` and commit it with the `PKGBUILD`.
- Run `namcap` on both the `PKGBUILD` and the built package, and fix what applies.

## Updates

The `Update packages` workflow runs every 2 hours. It runs each folder's `update.sh` and commits whatever changed, one commit per package.

- `update.sh` updates `pkgver`, `pkgrel` and the checksums in both `PKGBUILD` and `.SRCINFO`. The runner has no makepkg, so it edits `.SRCINFO` in place.
- It changes nothing and exits with 0 when there is no newer version.
- A failing script stops the whole run, so the other packages are not updated either. When an update needs a person, print a `::warning::` and exit with 0. Only fail on data that looks wrong.
