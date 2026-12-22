# Foundation path tables

These scripts generate `frameworks/Foundation/file_paths.inc` and `url_paths.inc`, the Foundation methods whose
arguments are paths or file URLs that the container translates.

The input is the list of Objective-C methods and the exports of Foundation and CoreFoundation of a host. Set `work` to a
scratch directory and `images` to a directory with the two binaries extracted from the shared cache of the device.

```sh
xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -framework Foundation tools/paths/methods.m -o "$work/methods"
codesign -f -s - --timestamp=none "$work/methods"
# On the device
./methods >methods.tsv
```

```sh
for library in Foundation CoreFoundation; do
    xcrun nm -gUj "$images/$library"
done >"$work/host.exports"
python3 tools/paths/generate.py "$work/methods.tsv" "$work/host.exports" >frameworks/Foundation/file_paths.inc
python3 tools/paths/generate_urls.py "$work/methods.tsv" "$work/host.exports" >frameworks/Foundation/url_paths.inc
```

## File URLs

`url_semantics.tsv` says how each method treats a symbolic link at the end of a URL, which its name does not tell:

* `follow` resolves the link in the container, and `entry` operates on the link.
* `atomic` depends on the write options. An atomic write replaces the link.
* `create_directory` and `wrapper_write` depend on other arguments.
* `custom` methods have handlers of their own in Foundation.
