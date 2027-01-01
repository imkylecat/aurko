# aurko

## Package names

Follow the [Arch package naming rules](https://wiki.archlinux.org/title/Arch_package_guidelines#Package_naming):

- Lowercase letters, digits and `@ . _ + -` only, and never starting with a hyphen or a dot.
- `-bin` for packages that ship a prebuilt program, `-git` and the like for packages built from a repository.
- A suffixed package has the plain name in `provides` and `conflicts`.
- Commands, menu entries and install folders keep the plain name, without the suffix.
