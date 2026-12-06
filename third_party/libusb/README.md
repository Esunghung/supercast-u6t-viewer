# libusb (bundled in the binary releases)

The release zips include **libusb 1.0.30** as a separate dynamic library
(`libusb-1.0.0.dylib`, in `Contents/Frameworks` of the app / plugin bundle).

- License: GNU Lesser General Public License v2.1 or later — full text in [`COPYING`](COPYING)
  (also shipped inside the bundle as `Contents/Resources/libusb-COPYING.txt`).
- Source: the unmodified upstream release
  `libusb-1.0.30.tar.bz2` (SHA-256 `fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf`),
  attached to every GitHub release of this project and available upstream at
  <https://github.com/libusb/libusb/releases/tag/v1.0.30>.
- Build: Homebrew's standard build of that source (`./configure && make install`, no patches).
  The only change after building is the library's install name
  (`install_name_tool -id @rpath/libusb-1.0.0.dylib`) and an ad-hoc code signature.
- Replacing it: the library is dynamically linked, so you can swap in your own build of libusb:
  replace `Contents/Frameworks/libusb-1.0.0.dylib` (install name `@rpath/libusb-1.0.0.dylib`),
  then re-sign the bundle with `codesign --force --deep --sign - <bundle>`.

libusb is not part of this project's own source code; this project's license applies only to
its own files.
